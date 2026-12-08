import Foundation

/// Manages the built-in TTS model catalog, download state and benchmarks.
actor TtsRepository {
    private let ttsStore: TtsStore
    private let fileStorage: FileStorage
    private let downloader = TtsModelDownloader()

    init(ttsStore: TtsStore, fileStorage: FileStorage) {
        self.ttsStore = ttsStore
        self.fileStorage = fileStorage
    }

    func allModels() async throws -> [TtsModelEntity] {
        try await ttsStore.models()
    }

    func getModel(_ modelId: String) async throws -> TtsModelEntity? {
        try await ttsStore.getModel(modelId)
    }

    func getDefaultModel() async throws -> TtsModelEntity? {
        try await ttsStore.getDefaultModel()
    }

    func allBenchmarks() async throws -> [TtsModelBenchmarkEntity] {
        try await ttsStore.benchmarks()
    }

    func ensureBuiltInModels() async {
        await recoverInterruptedDownloads()

        let existing = (try? await ttsStore.models()) ?? []
        let existingById = Dictionary(uniqueKeysWithValues: existing.map { ($0.id, $0) })

        for info in BuiltInTtsModels.models {
            if let current = existingById[info.id] {
                var updated = current
                updated.name = info.name
                updated.language = info.language
                updated.sizeBytes = info.sizeBytes
                updated.downloadUrl = info.downloadUrl
                updated.modelType = info.modelType
                try? await ttsStore.upsert(updated)
            } else {
                let entity = TtsModelEntity(
                    id: info.id, name: info.name, language: info.language, sizeBytes: info.sizeBytes,
                    downloadUrl: info.downloadUrl, localPath: nil,
                    downloadState: TtsDownloadState.notDownloaded.rawValue, downloadError: nil,
                    isDefault: false, modelType: info.modelType, speakerId: info.speakerId
                )
                try? await ttsStore.upsert(entity)
            }
        }

        if existing.isEmpty, let first = BuiltInTtsModels.models.first {
            try? await ttsStore.clearDefault()
            try? await ttsStore.setDefault(first.id)
            AppSettings.defaultTtsEngine = first.id
            return
        }

        // Drop catalog entries that no longer exist (e.g. removed int8 variants)
        // and fall back to the first catalog model if the default was removed.
        let catalogIds = Set(BuiltInTtsModels.models.map { $0.id })
        for model in existing where !catalogIds.contains(model.id) {
            await deleteModel(model.id)
            try? await ttsStore.deleteModel(model.id)
        }

        if (try? await ttsStore.getDefaultModel()) == nil, let first = BuiltInTtsModels.models.first {
            try? await ttsStore.clearDefault()
            try? await ttsStore.setDefault(first.id)
            AppSettings.defaultTtsEngine = first.id
        }
    }

    func updateSpeakerId(_ modelId: String, speakerId: Int) async {
        guard let model = try? await ttsStore.getModel(modelId) else { return }
        let maxSpeaker = BuiltInTtsModels.info(for: modelId)?.speakerCount ?? 1
        var updated = model
        updated.speakerId = min(max(speakerId, 0), maxSpeaker - 1)
        try? await ttsStore.upsert(updated)
    }

    func applyTtsConfiguration(defaultModelId: String, speakerIds: [String: Int]) async {
        let models = (try? await ttsStore.models()) ?? []
        for model in models {
            let pending = speakerIds[model.id] ?? model.speakerId
            let maxSpeaker = BuiltInTtsModels.info(for: model.id)?.speakerCount ?? 1
            let clamped = min(max(pending, 0), maxSpeaker - 1)
            if model.speakerId != clamped {
                var updated = model
                updated.speakerId = clamped
                try? await ttsStore.upsert(updated)
            }
        }
        try? await ttsStore.clearDefault()
        try? await ttsStore.setDefault(defaultModelId)
        AppSettings.defaultTtsEngine = defaultModelId
    }

    func saveBenchmark(_ benchmark: TtsModelBenchmark) async {
        try? await ttsStore.upsertBenchmark(TtsModelBenchmarkEntity(
            modelId: benchmark.modelId, speakerId: benchmark.speakerId,
            synthesisMs: benchmark.synthesisMs, audioDurationMs: benchmark.audioDurationMs,
            rtf: benchmark.rtf, sampleRate: benchmark.sampleRate, benchmarkedAt: benchmark.benchmarkedAt
        ))
    }

    func getBenchmark(_ modelId: String, speakerId: Int) async -> TtsModelBenchmark? {
        guard let entity = try? await ttsStore.getBenchmark(modelId, speakerId: speakerId) else { return nil }
        return TtsModelBenchmark(
            modelId: entity.modelId, speakerId: entity.speakerId, synthesisMs: entity.synthesisMs,
            audioDurationMs: entity.audioDurationMs, rtf: entity.rtf, sampleRate: entity.sampleRate,
            benchmarkedAt: entity.benchmarkedAt
        )
    }

    func downloadModel(
        _ modelId: String,
        useMirror: Bool = false,
        onProgress: @escaping (Float) -> Void
    ) async -> TtsModelDownloadResult {
        guard let model = try? await ttsStore.getModel(modelId) else {
            return .failure("找不到模型")
        }
        try? await ttsStore.updateDownloadState(modelId, state: .downloading, localPath: nil, error: nil)

        let targetDir = fileStorage.ttsModelDir(modelId: modelId)
        try? FileManager.default.removeItem(at: targetDir)
        Paths.createIfNeeded(targetDir)

        let info = BuiltInTtsModels.info(for: modelId)
        let auxiliaryFiles = info?.auxiliaryFiles ?? []
        let hasAuxiliary = !auxiliaryFiles.isEmpty

        let result: TtsModelDownloadResult
        if let base = info?.fileBaseUrl, !(info?.files.isEmpty ?? true) {
            let bases = useMirror ? BuiltInTtsModels.mirrorFileBaseUrls(for: modelId) : [base]
            result = await downloadFilesFromSources(
                bases: bases, files: info?.files ?? [], targetDir: targetDir, onProgress: onProgress
            )
        } else {
            let urls = useMirror ? BuiltInTtsModels.mirrorUrls(for: modelId) : [model.downloadUrl]
            guard !urls.isEmpty else {
                let error = useMirror ? "该模型暂无国内镜像下载源" : "模型下载地址无效"
                try? await ttsStore.updateDownloadState(modelId, state: .failed, localPath: nil, error: error)
                return .failure(error)
            }
            let archiveProgress: (Float) -> Void = hasAuxiliary ? { onProgress($0 * 0.85) } : onProgress
            result = await downloadArchiveFromSources(
                modelId: modelId, urls: urls, targetDir: targetDir,
                useMirror: useMirror, onProgress: archiveProgress
            )
        }
        if case .failure(let message) = result {
            cleanupPartialDownload(modelId)
            try? await ttsStore.updateDownloadState(modelId, state: .failed, localPath: nil, error: message)
            return result
        }

        if hasAuxiliary {
            let total = Float(auxiliaryFiles.count)
            for (index, aux) in auxiliaryFiles.enumerated() {
                let destination = targetDir.appendingPathComponent(aux.relativePath)
                let urls = useMirror
                    ? BuiltInTtsModels.mirrorUrls(for: aux)
                    : [aux.url]
                let auxProgress: (Float) -> Void = { fraction in
                    onProgress(0.85 + (Float(index) + fraction) / total * 0.15)
                }
                let auxResult = await downloadFileFromSources(
                    urls: urls, to: destination, onProgress: auxProgress
                )
                if case .failure(let message) = auxResult {
                    cleanupPartialDownload(modelId)
                    try? await ttsStore.updateDownloadState(modelId, state: .failed, localPath: nil, error: message)
                    return .failure(message)
                }
            }
            onProgress(1)
        }

        if TtsAssetResolver.isModelLayoutValid(targetDir, modelType: model.modelType) {
            try? await ttsStore.updateDownloadState(modelId, state: .downloaded, localPath: targetDir.path, error: nil)
            return .success
        }
        cleanupPartialDownload(modelId)
        let error = "模型文件不完整或格式无效"
        try? await ttsStore.updateDownloadState(modelId, state: .failed, localPath: nil, error: error)
        return .failure(error)
    }

    /// Downloads the model archive, trying each source in order and cleaning up
    /// any partial download between attempts.
    private func downloadArchiveFromSources(
        modelId: String,
        urls: [String],
        targetDir: URL,
        useMirror: Bool,
        onProgress: @escaping (Float) -> Void
    ) async -> TtsModelDownloadResult {
        var lastError = "下载失败"
        for url in urls {
            cleanupPartialDownload(modelId)
            Paths.createIfNeeded(targetDir)
            let result = await downloader.downloadAndExtract(
                url: url, targetDir: targetDir, onProgress: onProgress
            )
            if result.isSuccess { return result }
            lastError = result.message ?? "下载失败"
        }
        if useMirror, urls.count > 1 {
            return .failure("国内镜像下载失败（已尝试 \(urls.count) 个源）：\(lastError)")
        }
        return .failure(lastError)
    }

    /// Downloads a file-based model from each mirror base URL in order.
    private func downloadFilesFromSources(
        bases: [String],
        files: [String],
        targetDir: URL,
        onProgress: @escaping (Float) -> Void
    ) async -> TtsModelDownloadResult {
        var lastError = "下载失败"
        for base in bases {
            try? FileManager.default.removeItem(at: targetDir)
            Paths.createIfNeeded(targetDir)
            let result = await downloader.downloadFiles(
                baseUrl: base, files: files, targetDir: targetDir, onProgress: onProgress
            )
            if result.isSuccess { return result }
            lastError = result.message ?? "下载失败"
        }
        return .failure(lastError)
    }

    /// Downloads an auxiliary file from each source in order.
    private func downloadFileFromSources(
        urls: [String],
        to destination: URL,
        onProgress: @escaping (Float) -> Void
    ) async -> TtsModelDownloadResult {
        var lastError = "下载失败"
        for url in urls {
            try? FileManager.default.removeItem(at: destination)
            let result = await downloader.downloadFile(
                url: url, to: destination, onProgress: onProgress
            )
            if result.isSuccess { return result }
            lastError = result.message ?? "下载失败"
        }
        return .failure(lastError)
    }

    func recoverInterruptedDownloads() async {
        let models = (try? await ttsStore.models()) ?? []
        for model in models where model.downloadState == TtsDownloadState.downloading.rawValue {
            cleanupPartialDownload(model.id)
            await markDownloadInterrupted(model.id)
        }
    }

    func setDefaultModel(_ modelId: String) async {
        try? await ttsStore.clearDefault()
        try? await ttsStore.setDefault(modelId)
        AppSettings.defaultTtsEngine = modelId
    }

    func deleteModel(_ modelId: String) async {
        guard let model = try? await ttsStore.getModel(modelId) else { return }
        if let path = model.localPath {
            try? FileManager.default.removeItem(at: URL(fileURLWithPath: path))
        }
        fileStorage.deleteTtsModel(modelId: modelId)
        try? await ttsStore.updateDownloadState(modelId, state: .notDownloaded, localPath: nil, error: nil)
    }

    private func markDownloadInterrupted(_ modelId: String) async {
        try? await ttsStore.updateDownloadState(modelId, state: .failed, localPath: nil, error: "下载已中断，请重试")
    }

    private func cleanupPartialDownload(_ modelId: String) {
        try? FileManager.default.removeItem(at: fileStorage.ttsModelDir(modelId: modelId))
        try? FileManager.default.removeItem(at: fileStorage.ttsArchiveFile(modelId: modelId))
    }
}
