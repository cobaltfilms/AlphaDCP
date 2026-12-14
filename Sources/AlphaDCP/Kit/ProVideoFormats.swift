import MediaToolbox
import VideoToolbox

/// Apple's Pro Video Formats — decoders for DNxHD/DNxHR, AVC-Intra, XAVC,
/// XDCAM EX/HD/HD422, DVCPRO HD, HDV, IMX…, and the MXF reader — are loaded
/// only into apps that register them, as QuickTime Player and Final Cut do.
/// AlphaDCP never did, so Create Picture from Video failed on a DNxHR master
/// that QuickTime played: AVFoundation answered "Cannot Decode".
///
/// Registered once, before anything touches AVFoundation; harmless on a Mac
/// without the package.
public enum ProVideoFormats {
    private static let registration: Void = {
        MTRegisterProfessionalVideoWorkflowFormatReaders()
        VTRegisterProfessionalVideoWorkflowVideoDecoders()
    }()

    public static func register() { _ = registration }
}
