
# Stray Scanner App

The goal of this app, is to allow easy access to raw RGB-D video datasets recorded using LiDAR enabled iOS devices. The app can be downloaded for free [on the iOS App Store](https://apps.apple.com/us/app/stray-scanner/id1557051662).

<img src="images/screenshot.jpg" style="width: 250px" alt="Stray Scanner RGB-D scanning view">

## About this fork

This is a fork of [strayrobots/scanner](https://github.com/strayrobots/scanner), made to scan the rooms of a house and give the recording to an AI that rebuilds them in 3D. The App Store version is the original app, without these changes. The fork adds:

- A live overlay that shows what is completely scanned and what is not.
- Swipe to delete in the list of recordings.
- A video, depth maps, confidence maps and poses that always match frame by frame, also when the app skips frames.
- `tracking.csv`, which says how far ARKit trusts the pose of each frame.
- `pointcloud.ply`, a colored point cloud built during the recording, and `mesh.ply`, the ARKit mesh.
- A `README.md` in each recording, which explains the files, the units and the axes.

The files of the original format keep their names and their content. The app has no network code: everything stays on the device.

## Usage

Documentation can be found under the [docs](docs/) directory. The document [docs/format.md](docs/format.md) describes the data format and conventions used in the app.

## Related projects

- [StrayVisualizer](https://github.com/kekeblom/StrayVisualizer): a project to visualize the raw data collected by the app
- [MATLAB Scripts](https://github.com/PyojinKim/StrayScannerVisualizer): a set of tools to work with the data format in Matlab
- [Autolabel](https://github.com/ethz-asl/autolabel): an interactive volumetric labeling tool

## Contributing

Contributions are welcome. To contribute, simply open a pull request.

Some ideas for improvements include:
- Better scan viewer
- Better ways to organize scans, e.g. through tags
- Recording other modalities, such as audio, Wifi or GPS
- Direct upload to cloud services or S3

