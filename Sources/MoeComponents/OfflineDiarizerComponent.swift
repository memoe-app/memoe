import Foundation

// The models of FluidAudio's offline speaker diarizer (pyannote community-1
// segmentation, a WeSpeaker embedding, PLDA, VBx clustering), which a meeting
// uses once, after the call, to tell the voices apart better than the online
// diarizer can. docs/MEETING-ACCURACY.md, the after-call pass.
//
// Unlike the two components in `ComponentCatalog.all`, no build has ever
// carried these in the app, so there is nothing for a `prepare` build to copy
// out and nothing for a slim build to leave behind: they are fetched, and
// only fetched, by Memoe's own pinned and hash-checked fetcher. That is why
// they are not in `all` (whose every member a full build ships and
// `make-component-manifest.py` reads from the staged `Models/`), and why the
// table below is written here rather than generated from a staged folder.
//
// The table was measured, not copied: every file downloaded from the pinned
// commit on 2026-12-07 and hashed; the LFS sha256 the Hugging Face tree
// listing gives for each large file is the same, and `plda-parameters.json`
// is byte-identical to the online component's copy.

extension ComponentCatalog {

    /// The folder FluidAudio's loader reads: `<root>/speaker-diarization`,
    /// where `<root>` is the directory handed to
    /// `OfflineDiarizerModels.load(from:)`. Its own root, so these files never
    /// share a folder — or a fetch, or a revision marker — with the online
    /// diarizer's, which a full build links into the app.
    public static let offlineDiarizerRootName = "speaker-diarization-offline"

    /// The directory to hand to `OfflineDiarizerModels.load(from:)`.
    public static func offlineDiarizerRoot(in root: URL) -> URL {
        root.appendingPathComponent(offlineDiarizerRootName, isDirectory: true)
    }

    /// The pinned commit. The same one FluidAudio 0.17.4 pins for the
    /// diarizer repository (`Repo.diarizer.revision`), which is what lets
    /// Memoe write the library's revision marker truthfully
    /// (`DiarizerRevision`). A FluidAudio that pins another commit is
    /// refused at use (`OfflineDiarization.readiness`), never fed these.
    public static let offlineDiarizerRevision = "df2625ac79a7ac6b65ad868fee6d80f320da4232"

    /// Used once, when a meeting ends, for the final grouping of voices.
    public static let speakerDiarizationOffline = Component(
        id: "speaker-diarization-offline",
        folder: offlineDiarizerRootName + "/speaker-diarization",
        title: "the model that groups meeting voices after the call",
        without: "Meeting notes are still taken and speakers still told apart, by the quicker model the meeting already uses.",
        base: URL(string: "https://huggingface.co/FluidInference/speaker-diarization-coreml/resolve/\(offlineDiarizerRevision)/")!,
        files: [
            ComponentFile("Embedding.mlmodelc/analytics/coremldata.bin", 243, "8d6706436639b53830b4dbe8aaf9c9a843f7f582d63e16f3cb8bb7c6ccd58682"),
            ComponentFile("Embedding.mlmodelc/coremldata.bin", 704, "4a705bac27d151d9642f37609296042a15602a42253039e0921dc9e75da7e004"),
            ComponentFile("Embedding.mlmodelc/metadata.json", 2818, "1854371eb6b438fb8aeac96afb45c999af7902581c06afdfcd7ff3cb1ce66be5"),
            ComponentFile("Embedding.mlmodelc/model.mil", 78432, "22fa958aef72a561c21f874a07cbdcd30fdf40ee961c0bc2fb67c119273b46d3"),
            ComponentFile("Embedding.mlmodelc/weights/weight.bin", 13412288, "99356b2985b8d43880a657024d941d450b38820451ccff903f76ed4e52d1868b"),
            ComponentFile("FBank.mlmodelc/analytics/coremldata.bin", 243, "0e8bd3a8b82ac123580989f490e4d9245127c535857630b543311268accc3f0a"),
            ComponentFile("FBank.mlmodelc/coremldata.bin", 853, "57ac436bb0671cbb5527a339134d695f752eb77f7a18966b93c6835335595759"),
            ComponentFile("FBank.mlmodelc/metadata.json", 3409, "2623785f5d186893b82d01e84aa33a7704ef763c3309e02055f22dc9d871ce9a"),
            ComponentFile("FBank.mlmodelc/model.mil", 15667, "27aaeb21569e81bdbe2eef87789f50a37cfea800039bd134448a9417de2f30ed"),
            ComponentFile("FBank.mlmodelc/weights/weight.bin", 1776896, "9e83fdd3ea78064b078069e4d9141603c61c47a27fd19e7e3142ff7476f8db36"),
            ComponentFile("PldaRho.mlmodelc/analytics/coremldata.bin", 243, "8940ea6044dbcbefa22da8cc41e0b485e1fb5ed89aecaf37c6e0c483a97ddcd7"),
            ComponentFile("PldaRho.mlmodelc/coremldata.bin", 763, "4d9741477f721c79b09fcdfe455110c4b7d4272e2de3496bf1729d966d3ee418"),
            ComponentFile("PldaRho.mlmodelc/metadata.json", 2749, "b314cf25a93e46b4076883a6f5a2f8848b73c3851bd9d36074d067f35a1c7945"),
            ComponentFile("PldaRho.mlmodelc/model.mil", 7613, "83aee2e5310d19b5f202aea97d07a0e12102556d1b32ef3ed08b36f7f9725041"),
            ComponentFile("PldaRho.mlmodelc/weights/weight.bin", 200192, "80f7d229202636d372428c90596f11a91545f07da77259f07153aaf225914a36"),
            ComponentFile("Segmentation.mlmodelc/analytics/coremldata.bin", 243, "64265f8e7ad41a5f68d630c15288c2499cca5892ad49e20096819cdeac004cdb"),
            ComponentFile("Segmentation.mlmodelc/coremldata.bin", 812, "ea51481b8bd3e496ad3cf16f066ddaa37f20e8772eaac76b3393c28de20e06bc"),
            ComponentFile("Segmentation.mlmodelc/metadata.json", 3410, "88dbf0b07208fe142e1729c2b4c974ad3599fcb2ae5d5f18fce782b225384124"),
            ComponentFile("Segmentation.mlmodelc/model.mil", 43063, "d37e4ce30b406a6b34f765f769b9baed3178cc0c2b2e299c641daa43a052dd3f"),
            ComponentFile("Segmentation.mlmodelc/weights/weight.bin", 5959360, "c3189a64946c75bc24fcb98afe89ad78c52bdbadfdf65e857fb1b81e2cc9fbb2"),
            ComponentFile("plda-parameters.json", 89416, "38ee28d4269c076cef254ee760bbd811f0738a92e0f01f9699ad372828c5de8f"),
        ])

    /// Components no build carries, fetched only when wanted. Not in `all`:
    /// see the top of this file.
    public static let fetchOnly: [Component] = [speakerDiarizationOffline]
}
