import Foundation

/// The README.md of a recording folder. Its reader is an AI that gets the folder and nothing else.
struct ScanReadme {
    var deviceModel: String
    var systemVersion: String
    var appVersion: String
    var fpsSetting: Int
    var frameCount: Int
    var limitedFrameCount: Int
    var duration: TimeInterval
    var imageWidth: Int
    var imageHeight: Int
    var depthWidth: Int
    var depthHeight: Int
    var pointCount: Int
    var isPointCloudFull: Bool
    var meshFaceCount: Int
    var meshHasClasses: Bool
    var hasDistortion: Bool

    /// The model code, for example iPhone15,2. The name that the owner gave to the phone stays out.
    static func currentDeviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { bytes in
            String(decoding: bytes.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }

    static func currentSystemVersion() -> String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    static func currentAppVersion() -> String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "unknown"
        let build = info?["CFBundleVersion"] as? String ?? "unknown"
        return "\(version) (\(build))"
    }

    var text: String {
        return [facts, files, pairing, geometry, ScanReadme.python, limits].joined(separator: "\n\n") + "\n"
    }

    private var facts: String {
        return """
        # LiDAR scan

        An RGB-D recording of a real place, made with Stray Scanner (a fork of strayrobots/scanner) on an iPhone or iPad. Every saved frame has a colour image, a depth map, a confidence map and a camera pose.

        - Device: \(deviceModel), iOS \(systemVersion), app \(appVersion)
        - Saved frames: \(frameCount), numbered from 0, over \(String(format: "%.1f", duration)) s
        - Frame rate setting: \(fpsSetting) fps. The real rate can be lower, because the app skips frames when it is busy.
        - Frames with limited tracking: \(limitedFrameCount) (see `tracking.csv`)
        - Colour: \(imageWidth) x \(imageHeight) pixels. Depth and confidence: \(depthWidth) x \(depthHeight) pixels.
        """
    }

    private var files: String {
        var rows = [
            "| `rgb.mp4` | HEVC video without sound. Sample k is frame k. Its time is the timestamp of row k minus the timestamp of row 0. |",
            "| `depth/NNNNNN.png` | 16-bit grey, depth in millimetres along the optical axis (not along the ray). 0 is no value. |",
            "| `confidence/NNNNNN.png` | 8-bit grey: 0 low, 1 medium, 2 high. |",
            "| `odometry.csv` | One row for each frame: timestamp (s), frame, position x y z (m), rotation quaternion qx qy qz qw, intrinsics fx fy cx cy (pixels of the colour image), and the distortion centre, often empty. |",
            "| `tracking.csv` | One row for each frame: frame, tracking_state (`normal`, `limited`, `notAvailable`), reason (`initializing`, `excessiveMotion`, `insufficientFeatures`, `relocalizing`, or empty). |",
            "| `camera_matrix.csv` | 3 x 3 intrinsics of the last frame. Use the values of each row of `odometry.csv` instead. |",
            "| `imu.csv` | timestamp (s, same clock as `odometry.csv`), acceleration a_x a_y a_z in g with gravity included (1 g = 9.80665 m/s²), rotation rate alpha_x alpha_y alpha_z in rad/s. Axes of the phone held upright: x right, y up, z out of the screen. At rest the acceleration points to the ground: a phone held upright reads about (0, -1, 0). Negate it for tools that expect +1 g upward at rest. |"
        ]
        if pointCount > 0 {
            var row = "| `pointcloud.ply` | \(pointCount) coloured points in world coordinates, in metres. At most 5 frames a second, normal tracking and confidence 2 only, from 0.2 to 5 m, averaged in cubes of 1 cm. Good for a quick look; the depth maps hold more."
            if isPointCloudFull {
                row += " **Incomplete:** it reached its limit of points, so places that were scanned later are missing. Build your own cloud from the depth maps."
            }
            rows.append(row + " |")
        }
        if meshFaceCount > 0 {
            var row = "| `mesh.ply` | The ARKit mesh, \(meshFaceCount) triangles in world coordinates, in metres, without colour. It is coarse, and it can include places seen before the recording started."
            if meshHasClasses {
                row += " `classification` of a face: 0 none, 1 wall, 2 floor, 3 ceiling, 4 table, 5 seat, 6 window, 7 door."
            }
            rows.append(row + " |")
        }
        if hasDistortion {
            rows.append("| `distortion/NNNNNN.bin` | Lens distortion table of the frame, little-endian float32. |")
        }
        return "## Files\n\n| File | Content |\n|---|---|\n" + rows.joined(separator: "\n")
    }

    private var pairing: String {
        return """
        ## Pairing

        Pair by index only: video sample k, `depth/k`, `confidence/k`, row k of `odometry.csv` and row k of `tracking.csv` are the same moment. There is no hole in the numbers.

        The time between two frames is not constant. So read the video from the start and count the frames. Do not seek by frame number or by time, and do not let a tool make the rate constant. With ffmpeg, use `ffmpeg -i rgb.mp4 -fps_mode passthrough -start_number 0 %06d.png`.

        The video is in the landscape orientation of the sensor, like the depth maps. If the phone was held upright, turn an image 90 degrees clockwise to look at it, but use the original for all the geometry below.
        """
    }

    private var geometry: String {
        return """
        ## Geometry

        - World: right-handed, metres, y up (gravity). The origin is where tracking started: where the recording screen was opened, or where the app came back after an interruption. This can be before the first frame. `odometry.csv`, `pointcloud.ply` and `mesh.ply` use the same world.
        - Camera: the axes follow OpenCV: x right, y down, z forward, in the landscape image. The app already turned the ARKit camera (y up, z backward) by half a turn around x, so do not turn it again.
        - Pose: camera to world. `p_world = R(qx, qy, qz, qw) * p_camera + (x, y, z)`. The scalar qw comes last.
        - Intrinsics: for the colour image. Multiply fx and cx by depth width / colour width, and fy and cy by depth height / colour height, before you use them on a depth map. Pixel (0, 0) has its centre at (0.5, 0.5).

        This Python code turns one frame into coloured points in the world. It needs numpy and opencv-python.
        """
    }

    /// After a change, run it on a synthetic recording: a wrong sign here gives a wrong model.
    static let python = #"""
    ```python
    import cv2
    import numpy as np

    def rotation(qx, qy, qz, qw):
        x, y, z, w = np.array([qx, qy, qz, qw]) / np.linalg.norm([qx, qy, qz, qw])
        return np.array([
            [1 - 2 * (y * y + z * z), 2 * (x * y - z * w), 2 * (x * z + y * w)],
            [2 * (x * y + z * w), 1 - 2 * (x * x + z * z), 2 * (y * z - x * w)],
            [2 * (x * z - y * w), 2 * (y * z + x * w), 1 - 2 * (x * x + y * y)],
        ])

    def read_odometry(folder):
        rows = np.genfromtxt(f"{folder}/odometry.csv", delimiter=",", skip_header=1)
        return np.atleast_2d(rows)

    def read_images(folder):
        """Yields the colour images in order: the k-th one is frame k."""
        video = cv2.VideoCapture(f"{folder}/rgb.mp4")
        while True:
            ok, bgr = video.read()
            if not ok:
                return
            yield cv2.cvtColor(bgr, cv2.COLOR_BGR2RGB)

    def world_points(folder, odometry, k, rgb, min_confidence=2):
        """Returns the world positions (N, 3) in metres and the colours (N, 3) of frame k."""
        depth = cv2.imread(f"{folder}/depth/{k:06d}.png", cv2.IMREAD_UNCHANGED) / 1000.0
        confidence = cv2.imread(f"{folder}/confidence/{k:06d}.png", cv2.IMREAD_UNCHANGED)
        x, y, z, qx, qy, qz, qw, fx, fy, cx, cy = odometry[k, 2:13]
        sx, sy = depth.shape[1] / rgb.shape[1], depth.shape[0] / rgb.shape[0]
        v, u = np.nonzero((confidence >= min_confidence) & (depth > 0))
        d = depth[v, u]
        camera = np.stack([
            (u + 0.5 - cx * sx) / (fx * sx) * d,
            (v + 0.5 - cy * sy) / (fy * sy) * d,
            d,
        ], axis=1)
        world = camera @ rotation(qx, qy, qz, qw).T + np.array([x, y, z])
        colors = rgb[((v + 0.5) / sy).astype(int), ((u + 0.5) / sx).astype(int)]
        return world, colors

    if __name__ == "__main__":
        folder = "."
        odometry = read_odometry(folder)
        for k, rgb in enumerate(read_images(folder)):
            points, colors = world_points(folder, odometry, k, rgb)
            print(k, len(points), "points")
            break
    ```
    """#

    private var limits: String {
        return """
        ## Limits

        - The poses come live from ARKit and drift with the distance. No loop closure corrects `odometry.csv` afterwards, so a place that was scanned twice can appear double. For a long scan, refine the poses first (for example ICP or bundle adjustment).
        - Poses can jump after an interruption or a relocalization. Look for rows that are not `normal` in `tracking.csv`, and do not trust those poses. A large step between two positions is also a sign.
        - Depth is unreliable on glass, mirrors, and shiny or black surfaces, and at the edges of objects. Use confidence 2 where you can. The sensor reaches about 5 m.
        - The depth maps are small next to the colour images. Take the shape from the depth and the textures from the video.
        """
    }
}
