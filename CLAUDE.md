# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

FView is a fast native viewer of FITS files for macOS 14+, in Swift: AppKit windows, SwiftUI panels, Metal for images. Images come first; spectra and tables are planned for later, and such HDUs only show their header for now.

It is fully separate from `../QLFits`, the QuickLook extensions: some of its code was copied here, and nothing is shared. `FITSKit/Plot.swift`, `SpectralAxis.swift` and `Graph.swift` there are the starting point for spectra.

## Commands

`FView.xcodeproj` is generated: edit `project.yml` and run `xcodegen`, also after adding or removing files.

```sh
# Build, and run
./build.sh
open -a "$PWD/build/DerivedData/Build/Products/Release/FView.app" file.fits

# Tests: all, or one
xcodebuild -project FView.xcodeproj -scheme FView -derivedDataPath build/DerivedData test
xcodebuild -project FView.xcodeproj -scheme FView -derivedDataPath build/DerivedData -only-testing:Tests/Tests/testTiles test
```

## Architecture

- `Vendor/cfitsio`: unmodified CFITSIO sources, built as a static library. Swift mostly sees the short function names (`ffgpxvll`, not `fits_read_pixll`), the long ones being macros. Always pass a real `anynul` pointer: CFITSIO crashes on NaN pixels without it.
- `FITSKit`: reading and mathematics, with no interface code; this is what the tests cover, with synthetic files.
- `App`: the interface. `Document` opens the file, `ViewerModel` has the selected HDU, `ImageModel` the plane, cuts and readout of an image.

`FITSFile` is not thread safe. Once a document is open, it is used only through `FileReader`, which has a serial queue.

How an image gets to the screen:

- `FITSFile.readPlane` makes an overview of at most 2048 pixels a side, which is always drawn, and gives the automatic cuts and the histogram.
- When the zoom needs more, `ImageCanvas` asks `readTile` for 512 pixel tiles, binned by a power of two, and draws them over the overview. They are read one at a time, for the pixel readout to get in between.
- Textures have the values themselves (`r32Float`). The shader in `ImageRenderer` applies the cuts, stretch and colours, so changing those reads nothing.
- `PannerView`, over a corner of the canvas, draws the same overview texture whenever a part of the image is out of sight.
- Lines over the image and marks are `CAShapeLayer`s of the canvas, not drawn by the shader.
- The readout is always from the file, as the pixels on the screen may be averaged.

`PlotView` knows nothing about images, for spectra and light curves to use it later. Its axes and the thinning of points are in `FITSKit/PlotAxis.swift`; what it shows for a line or a circle over the image (`ImageModel.cut`) comes from `readProfile` and `readRadialProfile` by way of `ImageModel.profile`. An `Aperture` keeps the point as clicked; the centre found is in the `RadialProfile`.

The shader is compiled from a string at launch, because Xcode needs a separately downloaded toolchain for `.metal` files. Its `Uniforms` and `stretch` numbers have to match the Swift struct and the order of `DisplayStretch`.

Coordinates: image positions in the code count from 0 at the corner of the first pixel, upwards; FITS (`SkyCoordinates`, the readout) has the centre of the first pixel at 1.

File types are declared in `App/Info.plist`. Other apps may claim FITS under types of their own (AstroImageJ, QLFits), so those are listed too.
