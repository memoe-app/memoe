import Foundation

/// The name macOS puts on Memoe, and the words that explain it.
///
/// Memoe is signed with an individual Developer ID, so wherever macOS names
/// the developer it names the founder: the certificate's organisation is
/// `O=YISRAEL GOTTLIEB` (`codesign -d --extract-certificates`, docs/KEYS.md).
/// The one place a person meets it is the notice macOS posts when Memoe's
/// background job is written at first launch, and again when the welcome
/// adds Memoe to Login Items: software from that name "can run in the
/// background". People asked who that was (2026-10-06, 2026-12-08), so the
/// welcome, the Login Items row and Settings › Running in the background
/// say it before macOS does.
///
/// Spelled exactly as macOS prints it — capitals and all — so the line in
/// Memoe is recognisably the same name as the notice beside it.
/// `scripts/test-first-open.sh` holds it to the identity in docs/KEYS.md and
/// to docs/FIRST-OPEN.md, and refuses the name written anywhere else in
/// Sources. An organisation enrolment would change the certificate, and this
/// constant with it.
enum Publisher {
    static let signedName = "YISRAEL GOTTLIEB"

    /// The welcome's first screen. The background job is written at launch,
    /// so the notice can arrive while this screen is up.
    static let backgroundNotice =
        "macOS may show a notice that software from “\(signedName)” can run in the background. That's Memoe — it's published under its founder's name."

    /// Under a switch that makes macOS post that notice: the login item in
    /// the welcome, the ten-minute look in Settings.
    static let listedAs =
        "macOS lists it under “\(signedName)”, Memoe's founder."
}
