
# Data Specification

This document describes the data format recorded by the app.

The collected datasets are each contained in a folder, named after a random hash, for example `71de12f9`. A dataset folder has the following directory structure:

```
camera_matrix.csv
odometry.csv
imu.csv
depth/
  - 000000.png
  - 000001.png
  - ...
confidence/
  - 000000.png
  - 000001.png
  - ...
distortion/          (optional, present when lens distortion data is available)
  - 000000.bin
  - 000001.bin
  - ...
rgb.mp4
tracking.csv
pointcloud.ply       (optional)
mesh.ply             (optional)
README.md
```

`tracking.csv`, `pointcloud.ply`, `mesh.ply` and `README.md` are additions of this fork. The other files keep the format of [strayrobots/scanner](https://github.com/strayrobots/scanner). Recordings made with an older version do not have the new files.

## Pairing

Pair the files by index only. Sample k of `rgb.mp4`, `depth/k`, `confidence/k`, row k of `odometry.csv` and row k of `tracking.csv` are the same moment. This holds for every fps setting and when the app skips frames. The numbers start at 0 and have no holes. If a frame cannot be written to one of these files, it is left out of all of them.

Recordings made before this rule can have a video that is one frame short at the start.

If the app stops in the middle of a recording, the last seconds of the video are missing, and `README.md` and the `.ply` files too. The pairing still holds for the samples that the video has.

## Files

`rgb.mp4` is an HEVC encoded video, which contains the recorded data from the iPhone's camera. It is in the landscape orientation of the sensor. The time of sample k is the timestamp of row k of `odometry.csv` minus the timestamp of row 0, so the time between two samples is not constant. Read the video from the start and count the frames. With ffmpeg, add `-fps_mode passthrough`: without it, ffmpeg repeats and drops frames to make the rate constant.

The bitrate depends on the resolution and on the fps setting: about 20 Mbit/s for 1920 x 1440 at 60 fps, 14 Mbit/s at 30 fps and 3 Mbit/s at 1 fps.

The `depth/` directory contains the depth maps. One `.png` file per rgb frame. Each of these is a 16 bit grayscale png image. They have a height of 192 elements and width of 256 elements. The values are the measured depth in millimeters, for that pixel position, along the optical axis of the camera. The value 0 means that there is no measurement. In [OpenCV](https://docs.opencv.org/4.5.5/), these can be read with `cv2.imread(depth_frame_path, -1)`.

The `confidence/` directory contains confidence maps corresponding to each depth map. They are grayscale png files encoding 192 x 256 element matrices. The values are either 0, 1 or 2. A higher value means a higher confidence.

The `camera_matrix.csv` is a 3 x 3 matrix containing the [camera intrinsic parameters](https://en.wikipedia.org/wiki/Camera_resectioning#Intrinsic_parameters) from the final recorded frame. This file is kept for backwards compatibility; for per-frame intrinsics use the `fx`, `fy`, `cx`, `cy` columns in `odometry.csv`.

The `odometry.csv` file contains the camera pose and intrinsics for each frame. The first line is a header. The meaning of the fields are:

| Field | <div style="width: 500px">Meaning</div> |
|---|---|
| timestamp | Timestamp in seconds |
| frame | Frame number to which this pose corresponds to e.g. `000005` |
| x | x coordinate in meters from when the session was started |
| y | y coordinate in meters from when the session was started |
| z | z coordinate in meters from when the session was started |
| qx | x component of quaternion representing camera pose rotation |
| qy | y component of quaternion representing camera pose rotation |
| qz | z component of quaternion representing camera pose rotation |
| qw | w component of quaternion representing camera pose rotation |
| fx | Horizontal focal length in pixels |
| fy | Vertical focal length in pixels |
| cx | Principal point x coordinate in pixels |
| cy | Principal point y coordinate in pixels |
| distortion_center_x | x coordinate of the lens distortion center in pixels (empty if unavailable) |
| distortion_center_y | y coordinate of the lens distortion center in pixels (empty if unavailable) |

The position and the quaternion map camera coordinates to world coordinates: `p_world = R(q) * p_camera + (x, y, z)`. The world is the one of ARKit: meters, y up. The camera axes follow OpenCV: x right, y down, z forward, in the landscape image. The app multiplies the ARKit rotation, where y is up and z is backward, by a half turn around x.

The intrinsics are for the color image. Scale them to the size of the depth map before you unproject a depth pixel: multiply `fx` and `cx` by `depth width / color width`, and `fy` and `cy` by `depth height / color height`. The center of pixel (0, 0) is at (0.5, 0.5).

The `tracking.csv` file says how far ARKit trusts the pose of each frame. The first line is a header. The meaning of the fields are:

| Field | <div style="width: 500px">Meaning</div> |
|---|---|
| frame | Frame number, as in `odometry.csv` |
| tracking_state | `normal`, `limited` or `notAvailable` |
| reason | For `limited`: `initializing`, `excessiveMotion`, `insufficientFeatures` or `relocalizing`. Otherwise empty |

Poses can jump after an interruption or a relocalization. Do not trust the pose of a frame that is not `normal`.

The `pointcloud.ply` file is a colored point cloud that the app builds during the recording. It is a binary little-endian PLY in world coordinates, with `x y z` as float (meters) and `red green blue` as uchar. It uses at most 5 frames per second, only frames with `normal` tracking, only depth of confidence 2, and only depth from 0.2 to 5 m. All the points in a cube of 1 cm become one point, with their average position and color. It holds at most 3 million points. When it reaches this limit, it gets no new points, and the `README.md` of the recording says so.

The `mesh.ply` file is the mesh of ARKit, as a binary little-endian PLY in world coordinates, in meters. The vertices have `x y z` as float. The faces have `vertex_indices` (uchar count, int indices) and, if ARKit gives it, `classification` as uchar: 0 none, 1 wall, 2 floor, 3 ceiling, 4 table, 5 seat, 6 window, 7 door. The mesh can include places that ARKit saw before the recording started.

The `README.md` file describes the recording for a reader who has only the folder, for example an AI. It holds the device model, the iOS and app versions, the number of frames, the conventions above, and Python code that turns a depth map into colored points in the world. It holds no device name and no location.

The `distortion/` directory contains per-frame lens distortion lookup tables, present only when the device exposes calibration data. Each `.bin` file is a raw array of little-endian `float32` values mapping radial distance from the distortion center to a correction factor. The number of entries is `file_size_in_bytes / 4`. The filenames correspond to the `frame` field in `odometry.csv`.

The `imu.csv` file contains timestamps, linear acceleration readings and angular rotation readings. The first line is a header. The meaning of the fields are:

| Field | <div style="width: 500px">Meaning</div> |
|---|---|
| timestamp | Timestamp in seconds |
| a\_x | Acceleration in g in x direction |
| a\_y | Acceleration in g in y direction |
| a\_z | Acceleration in g in z direction |
| alpha\_x | Rotation in rad/s around the x-axis |
| alpha\_y | Rotation in rad/s around the y-axis |
| alpha\_z | Rotation in rad/s around the z-axis |

The acceleration is the raw value of Core Motion: it includes gravity, and 1 g is 9.80665 m/s^2. Earlier versions of this document said m/s^2, but the app has always written g. The axes are those of the device held upright: x right, y up, z out of the screen. At rest the vector points to the ground: a phone held upright reads about (0, -1, 0). Negate it for tools that expect +1 g upward at rest. The timestamps use the same clock as `odometry.csv`.
