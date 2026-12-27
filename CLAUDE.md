# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

FView is a fast native viewer of FITS files for macOS 14+, in Swift: AppKit windows, SwiftUI panels, Metal for images. It shows images, spectra, light curves and tables, the latter also from VOTables, Parquet, Avro and files of text.

It is fully separate from `../QLFits`, the QuickLook extensions: some of its code was copied here, and nothing is shared.

## Commands

`FView.xcodeproj` is generated: edit `project.yml` and run `xcodegen`, also after adding or removing files.

```sh
# Build, and run; with `install`, also put it into /Applications
./build.sh
open -a "$PWD/build/DerivedData/Build/Products/Release/FView.app" file.fits

# Tests: all, or one
xcodebuild -project FView.xcodeproj -scheme FView -derivedDataPath build/DerivedData test
xcodebuild -project FView.xcodeproj -scheme FView -derivedDataPath build/DerivedData -only-testing:Tests/Tests/testTiles test
```

## Architecture

- `Vendor/cfitsio`: CFITSIO sources, built as a static library. The only change is in `ffgttb` of `getkey.c`, where three errors were compared and not assigned (`return(*status == BAD_NAXES)`), and a damaged header gave a random number of columns: to be made again after an update, unless it has it. Swift mostly sees the short function names (`ffgpxvll`, not `fits_read_pixll`), the long ones being macros. Always pass a real `anynul` pointer: CFITSIO crashes on NaN pixels without it.
- `Vendor/sep`: the C sources of SEP-X, unchanged, built as a static library, for the background of images and the detection of objects.
- `FITSKit`: reading and mathematics, with no interface code; this is what the tests cover, with synthetic files.
- `App`: the interface. `Document` opens the file, `OpenFile` has its HDUs and reader, `ViewerModel` the files of a window and the selected HDU, `ImageModel` the plane, cuts and readout of an image, `SpectrumModel` a spectrum or a light curve, `TableModel` the rows of a table.

A window (`DocumentWindowController`) may have several files, each with a `Document` of its own. AppKit wants a window to be of one document: it is given that of the current file each time this changes, for the title, and the window itself closes the others. `DocumentController.place` decides where a file goes. HDUs are known by `HDUReference`, their numbers being the same in different files. Windows of plots belong to `ViewerModel` and not to the documents, as AppKit closes a document with its last window.

Images of different files go together in groups (`FITSKit/HDUGroups.swift`), by the names and the order of their HDUs unless changed by hand, to be blinked (`Blinking.swift`). `ViewerModel` keeps an `ImageModel` for each image of the group shown so far, and `ImageCanvas` a `Content`, for going from one to another to read nothing: the view stays, so nothing in it may be of a single image only. Unless `matching` is off, when each image has a view of its own (`Content.view`), one of them is the `frame`: the layouts of the others have its units (`ImageLayout.matching`), and the middle and the scale of the canvas mean the same in all of them. `pixelSize` is what a pixel takes in these units: use `pixelScale` of the canvas for lengths in pixels.

Images of a group may be side by side (`Tiles.swift`, `ViewerModel.isTiled`), each in an `ImageCanvas` of its own; `ViewerModel.image` is the selected one, and `ViewerModel.canvas` its view. When matched, one canvas leads (`lead`): that moved by hand, or the one fitted to its view, or else the selected one; the others `follow` its middle and scale. The cut belongs to the selected image; the others get it as `sharedCut`, in their own pixels, and `ProfilePane` puts their `sharedProfile`s in those of the selected one.

`FITSFile` is not thread safe. Once a document is open, it is used only through `FileReader`, which has a serial queue.

Tables of other formats (`FITSKit/OtherFormats.swift`: `TextTable`, `VOTable`, `Parquet`, and `Avro`, which makes its columns by means of the latter) become FITS files in the memory of CFITSIO when opened (`NewTable.swift`), so reading them is the same as for any other. The interface hides the made-up HDUs and headers (`FITSFile.isConverted`, `ViewerModel.listed`). A new format only has to fill `NewColumn`s. Nothing read from a file may be trusted there: a wrong count is a crash in Swift. Lists of any length and binary cells go to the heap of the FITS table, as variable-length columns; texts of a list are separated by line ends. A folder of Parquet or Avro files is a single table too (`Folder.swift`): `ColumnParts` joins the values of each column before it is known what the column is to be like, as the files may differ.

Three images of a group may make a colour one (`Combined.swift`, `ViewerModel.isCombined`), in the one `ImageCanvas`: `ViewerModel.channels` has them, found by the wavelengths of `FITSKit/Filters.swift` or chosen by hand, and the canvas draws the `Content` of each into its own colour of the screen (`ImageRenderer.Layer.channel`), with its own cuts and layout. With `ViewerModel.keepsColours` the renderer collects the values of the three in a texture first (`joint`), as the colours depend on all of them. The selected image is one of them; if another one is selected, `channels` is empty and it is seen by itself. They are always matched. `ViewerModel.together` has the images with the same cut, side by side or in colour.

How an image gets to the screen:

- `FITSFile.readPlane` makes an overview of at most 2048 pixels a side, which is always drawn, and gives the automatic cuts and the histogram.
- When the zoom needs more, `ImageCanvas` asks `readTile` for 512 pixel tiles, binned by a power of two, and draws them over the overview. They are read one at a time, for the pixel readout to get in between.
- Textures have the values themselves (`r32Float`). The shader in `ImageRenderer` applies the cuts, stretch and colours, so changing those reads nothing.
- `PannerView`, over a corner of the canvas, draws the same overview texture whenever a part of the image is out of sight.
- `SkyOverlay` draws the grid of coordinates and the arrows to the north and the east. `FITSKit/SkyGrid.swift` finds its lines as contours of the positions of the pixels, for it to work with all the projections and at the poles.
- Lines over the image and the mark of the pointer are `CAShapeLayer`s of the canvas. The rings of a catalogue, which may be a million, are drawn by the shader.
- `CatalogueModel` belongs to `ViewerModel`, not to the image, for the marks to stay when going from one image to another. Its table may be of another file. `CatalogueMarks` in `FITSKit` finds the positions in the image.
- `DetectedObjects` (`FITSKit/Detection.swift`) of an image are made into a table in the memory, for them to be marked, shown and saved as any other: the table is a document of its own (`ViewerModel.publish`), added to the window at once, and replaced when they are found anew. `HDUOptions.tables` has the ones there are for an image. Its `ImageModel` may be made anew when coming back to it, so compare the `HDUOptions`, which stay.
- `CalibrationModel`, one per image in `HDUOptions`, finds the zero point: objects found already (`HDUOptions.found`, if nothing has changed since), stars of `PhotometricCatalogue` (`FITSKit/PhotometricCatalogue.swift`, which brings them to common systems by the conversions of STDPipe) or of an open table, and `Calibration` (`FITSKit/Calibration.swift`), which matches them and does the fit of `photometry_model.match` of STDPipe: to be kept the same as there. Its stars are marked and shown as the objects are, and so are `CalibratedObjects`, all those found with their magnitudes. The zero point is for the aperture it was found with: whatever uses it has to measure in the same one (`FITSFile.readAperture`), and only if `isValid`.
- `OnlineData` is the model of a window for getting data from the network, apart from the windows of documents: the region of the sky is common to whatever is asked for, with a tab for each kind (`Kind`). Images of surveys (`OnlineImages.swift`, `FITSKit/HiPS.swift`) are cut out by HiPS2FITS, after the registry of CDS (MocServer) has told the size of their pixels, or in the pixels of the image (`HiPS.Grid`), when the coordinates are written anew in the answer, which lacks the SIP terms; `ViewerModel.compare` puts one in the group of the image shown. `FITSKit/Names.swift` finds positions by names: the services are asked one after another, starting with that which answered last. `FITSKit/VizieR.swift` makes the addresses and reads the answers, where errors are told in the VOTable itself, also when there are no rows. `FITSKit/TAP.swift` has the queries in ADQL and the answers of the services, and `QueryModel` (`OnlineTables.swift`) their tables and columns, and the jobs: made, started, asked how they go, and deleted. The tables become documents in the memory, added to the window of the image by `Document.show(staysBehind:)` without leaving it.
- `RowSelection` has the rows selected in a table, by those of the file. `OpenFile` keeps one per HDU, and the `TableModel`, the `CatalogueModel` and the canvas all use the same one: that is how clicking a mark selects its row, and the other way round.
- Automatic cuts are only of the pixels in the DATASEC of the header (`DataSection`, `FITSPlane.section`), if it fits the image; the histogram and the statistics are of all.
- Local cuts are of the part in sight (`ImageModel.visible`, told by the canvas), computed once it stops moving from what `FITSFile.readPart` reads: the overview is too coarse for that in large images, averaging the noise away.
- Statistics (`FITSKit/ImageStatistics.swift`) are read from the file a piece at a time, each a separate job of the `FileReader`, and only while `ViewerModel.showsInspector`. The median is of a sample in larger images. Those of the columns of a table (`ColumnStatistics.swift`) are for the rows that satisfy the filter, and read only for the columns in sight.
- `Overview` (`FITSKit/Overview.swift`) makes the rows of the overview in the inspector from the header; keywords missing in an extension are looked for in the primary HDU. `HeaderWindowController` shows the header of one HDU in a window of its own, whatever is selected; it is closed with the file.
- `Corrections` (`FITSKit/Corrections.swift`) are chosen for each image in the inspector (`CorrectionsView`), kept in `HDUOptions`, and made into an `ImageCorrection` for a plane, with the map of the background and the pixels of the dark and the flat (`CalibrationFrame`, which images share). It is applied in `FITSFile` to the pixels as they are read, before averaging, and `Smoothing` after it by `readRectangle`, which reads the pixels around too: everything that reads pixels of an image to show or measure them has to be given `ImageModel.correction`. `correctionNumber` tells what was made with an older one.
- The readout is always from the file, as the pixels on the screen may be averaged.

A plot of a table or of an image profile can move to a window of its own (`PlotWindowController`); `ViewerModel` then keeps the model it is of when another HDU is selected. The zoom is in `PlotZoom`, for it to stay as the view is made anew. Gestures zoom both axes of a plot only if its `PlotData` is a plane (`isPlane`), or its height was chosen already.

For the row selected in a table, `ColumnPlotModel` also plots lists in its cells against each other, with errors, bands, forced photometry and limits found by the names of the columns (`FITSKit/Lists.swift`), and `CutoutsPane` shows the images in its cells, each being a FITS file in memory.

Crowded points of a table are coloured by their density (`FITSKit/PointDensity.swift`), decided anew for each range shown.

`PlotView` knows nothing about what it shows, being used for images and spectra alike. Its axes and the thinning of points are in `FITSKit/PlotAxis.swift`; what it shows for a line or a circle over the image (`ImageModel.cut`) comes from `readProfile` and `readRadialProfile` by way of `ImageModel.profile`. For spectra it also passes on the range selected to fit a line in (`FITSKit/LineFit.swift`). An `Aperture` keeps the point as clicked; the centre found is in the `RadialProfile`. Its plot may be hidden (`ViewerModel.showsCirclePlot`), so what is in the circle is measured by `ImagePane`, and not by the plot. Remove cuts by `ViewerModel.removeCut`, for the next one to be plotted. It shares the place under the image with the plot of the calibration: `ViewerModel.plots` has those there, and `frontPlot` the one seen.

Sections of the inspector are laid out by `InspectorRow` for controls and `InspectorValue` for what is found, with the same column of names in all; what is measured (the circle, the line fitted) is a `MeasuredSection` of `MeasuredRow`s, which can be copied.

Spectra and light curves are grouped as images are, by `FITSFile.graphKind`, which tells them by the header only: it has to agree with `plot`. `Overplot` has those of a group to be plotted together, `Plot.converted` puts them on the axis of the selected one, and `SpectrumModel` composes the `PlotData`: its own series come first, then the others, then the fit. `OpenFile` keeps the plots read. `FITSKit/Spreading.swift` finds how far to move them apart, for the range in sight, which `PlotView` tells; the logarithmic scale has a composition of its own, as they are multiplied there.

The lines fitted (`FittedLine`) are kept in `HDUOptions`, with one of them selected; those fitted together have the same `blend`, and are fitted anew and removed all at once; `FittedLines` (`FITSKit/FittedLines.swift`) has them all measured, and makes their table, which is replaced as they change, as those of the objects are (`ViewerModel.replace`).

`DateAxis` (`FITSKit/DateAxis.swift`) has the times of a light curve as dates, by the name of their column or the header, for the ticks and the readout only (`ViewerModel.showsDates`): the values in the plot, its zoom and what is saved stay as in the file.

`Periodogram` (`FITSKit/Periodogram.swift`) is that of a light curve, on the grid of the period search of lcserver, the sums being made by FFT for times at any steps (`FrequencySums`); its `window` is that of the times alone, by which aliases are marked only where there are such. `PeriodFit` fits harmonics to its peaks, ranks them, and gives the errors, as `refine_peaks` of lcserver does: to be kept the same as there, but for the multiples of a period, which are only told apart here. `BoxSearch` (`FITSKit/BoxSearch.swift`) looks for dips instead: its grid and power are as `_bls_power` of lcserver, but finer, and the peaks are fitted by a dip with smooth sides and compared with the multiples of their periods here only. `PeriodModel` has either a `Periodogram` or a `BoxSearch` (`isFound`). All take a `LightCurve` (`FITSKit/LightCurve.swift`), which has the points by bands: about their own levels all together for the periodogram, and each with harmonics of its own for the fit. It comes from the series of a light curve and of those plotted with it (`SpectrumModel.curve`), from the columns of a table by the names in another one (`RowBands`, `RowPlot`), or from the lists of an alert (`ListPlot.curve`). `PeriodModel` (`App/Period.swift`) has what was found and the period chosen: one per HDU in `HDUOptions` for light curves, and for tables those of `ColumnPlotModel`, one for each row with lists, as it is another object; `folded` puts the `PlotData` against the phase, with each point there twice, which the readout has to take into account.

`EarthMotion` (`FITSKit/EarthMotion.swift`) has the velocity of the observer by the header, always computed, as the values in headers differ in their signs. When it is added (`HDUOptions.correctsMotion`), redshifts of the lines and of the marks are barycentric, and the marks are drawn where they are seen (`LineMarks.markers(motion:)`).

`LineMarks` has the spectral lines marked and their shift. It belongs to `ViewerModel`, for one-dimensional spectra, images of two-dimensional ones (`ImageModel.spectral`) and cuts through these to have the same.

`AppSettings` has what is chosen in the Settings window: the defaults that a `ViewerModel` copies when made, so that changes in a window are for it only. What depends on the data (cuts and colours, logarithmic scales, sizes of lines and circles) is in `HDUOptions`, which `OpenFile` keeps for each HDU, with what is to be there when coming back to it (the plane, the cut, the line fitted), as models of images and spectra do not stay (those of tables do, in `OpenFile.table`), and is not shared even in a group, unless asked for by `ViewerModel.shareDisplay`. By itself only the layout of the windows is remembered. AppKit always saves the windows when quitting (`NSQuitAlwaysKeepsWindows`), and `DocumentController` reopens their documents only if that is chosen there.

`FITSFile.plot` (`FITSKit/Plot.swift`) decides whether an HDU is a spectrum or a light curve, by the names of its columns or the axes of its image; anything else is nil. An image or a table that is a spectrum too becomes an `ImageModel` or a `TableModel` only when the user asks for it.

`TableModel` reads the text of the cells in blocks as the `NSTableView` asks for them, whatever the number of rows; sorting and filtering make a list of the rows to show, which `ColumnPlotModel` plots too. Filters are expressions for the parser of CFITSIO, which takes 64-bit integers as floating point: `FITSFile.rows` does those by itself. Integers never go through floating point, for the long identifiers of catalogues to stay exact.

Tables are saved by `FITSFile.save` (`FITSKit/Export.swift`): to FITS as the bytes of the rows, with their lists moved in the heap, and to CSV as values. Corrected images are saved by `FITSFile.save` of `FITSKit/ExportImage.swift`, which leaves out the records of the header that would not be true any more. Plots are saved by `PlotView.picture`, which draws a copy of the view; what is outside the view, as the names of the bands, comes from `PlotData.legend`. Pictures of images are drawn by `ImageRenderer` into memory: `ImageCanvas.picture` has what is in the window, `ImagePicture.whole` the whole plane, by bands of rows.

The shader is compiled from a string at launch, because Xcode needs a separately downloaded toolchain for `.metal` files. Its `Uniforms` and `stretch` numbers have to match the Swift struct and the order of `DisplayStretch`.

`ImageLayout` (`FITSKit/ImageLayout.swift`) has where the pixels of an image go: as they are, or on a map of the sky with the north up and free of distortions (`SkyPlane`), only turned when the coordinates are not good enough for that. The image is drawn by a mesh of it, never resampled. The middle and the scale of `ImageCanvas` are in the units of the layout, and the panner, the grid and the buffers of the marks too; the cuts, the tiles and the readout are in the pixels of the image. Only `viewPoint` and `imagePoint` go from one to the other: a straight line or a circle in the image may be curved on the screen (`trace`).

Coordinates: image positions in the code count from 0 at the corner of the first pixel, upwards; FITS (`SkyCoordinates`, the readout) has the centre of the first pixel at 1.

File types are declared in `App/Info.plist`. Other apps may claim FITS under types of their own (AstroImageJ, QLFits), so those are listed too.
