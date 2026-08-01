import AynCore
import Foundation

extension CaptionPipeline {
    /// The pipeline wired to the models this app actually runs.
    ///
    /// The pipeline names only protocols, so that its ordering, its queue caps
    /// and what it does with a segment it drops can be driven without CoreML or
    /// MLX. This is the one place that binds those protocols to the things that
    /// do need them — which is why the memory line, the last thing in the
    /// pipeline that only MLX could answer, is attached here rather than
    /// reached for from inside.
    static func app(modelID: String? = nil, store: CaptionStore) -> CaptionPipeline {
        let pipeline = CaptionPipeline(
            transcriber: SpeechBackend.selected.makeRecognizer(),
            translator: modelID.map { Translator(modelID: $0) } ?? Translator(),
            detector: SpeechDetector(),
            store: store
        )
        pipeline.memoryDescription = { MLXBufferPool.description }
        return pipeline
    }
}
