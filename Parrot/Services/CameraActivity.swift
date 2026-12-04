import Foundation
import CoreMediaIO

/// Whether any camera on this Mac is in use, by any app, for screen recording. A
/// call with your camera on is a video call worth recording; a WhatsApp or
/// phone call with the camera off is audio only, so the screen stays out.
///
/// Reads the same "is running somewhere" flag macOS's green camera light
/// follows. It never opens a camera, so it needs no camera permission.
enum CameraActivity {

    static func anyCameraInUse() -> Bool {
        devices().contains { isRunningSomewhere($0) }
    }

    /// For the log: how many cameras this Mac reports, so a sandbox that hides
    /// them (0) can be told apart from cameras that are simply off.
    static func cameraCount() -> Int { devices().count }

    private static func devices() -> [CMIOObjectID] {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        let system = CMIOObjectID(kCMIOObjectSystemObject)
        var size: UInt32 = 0
        guard CMIOObjectGetPropertyDataSize(system, &address, 0, nil, &size) == 0, size > 0 else { return [] }
        var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
        var used: UInt32 = 0
        guard CMIOObjectGetPropertyData(system, &address, 0, nil, size, &used, &ids) == 0 else { return [] }
        return Array(ids.prefix(Int(used) / MemoryLayout<CMIOObjectID>.size))
    }

    private static func isRunningSomewhere(_ device: CMIOObjectID) -> Bool {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIODevicePropertyDeviceIsRunningSomewhere),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeWildcard),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementWildcard)
        )
        var running: UInt32 = 0
        var used: UInt32 = 0
        let status = CMIOObjectGetPropertyData(device, &address, 0, nil,
                                               UInt32(MemoryLayout<UInt32>.size), &used, &running)
        return status == 0 && running != 0
    }
}
