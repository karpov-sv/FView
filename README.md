# FView

A fast native viewer of FITS files for macOS 14 and later: images, spectra, light curves and tables. Tables may also be in VOTable, Parquet, Avro and text files, including alerts of ZTF and Rubin with their light curves and cutouts.

It also measures what it shows: profiles and photometry of stars, detection of objects, photometric calibration by catalogues, and fits of spectral lines. Catalogues and images of the sky surveys can be fetched for the same place of the sky.

It is written in Swift, with Metal for the images, and needs nothing but the system: [CFITSIO](https://heasarc.gsfc.nasa.gov/docs/software/fitsio/) is built in, and so is [SEP-X](https://github.com/karpov-sv/sep).

<img src="Screenshots/rgb.png" alt="M51 in colour, made of images in three filters of SDSS">

## Installation

Download `FView-….zip` from [Releases](https://github.com/karpov-sv/FView/releases), unpack it and move the app into `/Applications`. It is for both Apple silicon and Intel.

The app is not notarised by Apple, so macOS does not open it the first time. Try to open it, close the message, then go to **System Settings → Privacy & Security**, scroll down to **Security**, click **Open Anyway** and confirm. This has to be done once for each version downloaded.

Or, in Terminal, remove the mark that it was downloaded. macOS does not check the app then, so do this only with one from the page above:

```sh
xattr -d com.apple.quarantine /Applications/FView.app
```

### Building

It takes Xcode, and no Apple developer account:

```sh
./build.sh install
```

This puts the app into `/Applications`, in place of the one there: quit it first. For another folder, add it at the end, as in `./build.sh install ~/Applications`. Without `install`, the app stays in `build/DerivedData/Build/Products/Release`. **About FView** tells which build it is.

## Files

| Format | Extensions | |
| --- | --- | --- |
| FITS | fits, fit, fts, ft, fz, and those of instruments, as pha, lc or evt | Compressed images too |
| VOTable | vot, votable, xml | Text and binary data |
| Parquet | parquet, parq, pq | All the usual compressions except LZO |
| Avro | avro | With the schema inside; uncompressed, Deflate, Snappy or Zstandard |
| Text | csv, tsv, tab, txt, dat, cat, asc, ascii, ecsv | Including the catalogues of SExtractor |

Any of these may also be compressed by gzip.

**File → Open Folder…** (⇧⌘O) opens all the Parquet or Avro files of a folder and its subfolders as a single table, as for a folder of alert packets. The files may differ in their columns; those that cannot be read are left out, with a warning.

Files opened later join the window that is there, with their HDUs in the list on the left; dropping files on that list adds them too. **File → Open in New Window…** (⌥⌘O) and **Move File to New Window** give a file a window of its own, as Settings may do for all of them. Files can also be dragged by their names: within the list, to that of another window, or out of the windows for a new one. **Close File** (⇧⌘W) closes the current one, and ⌘W the window with all it has.

## Images

- Only what is on the screen is read in full detail, so large images open quickly. Cubes have a slider for their planes.
- Scroll to move, pinch or ⌘-scroll to zoom, double-click to fit. A panner in the corner shows the whole image. Each image is seen as it was left when coming back to it, while its file is open.
- Position, value and sky coordinates of the pixel under the pointer, always in full resolution. Undefined pixels are cross-hatched.
- Cuts by zscale, percentile or the full range, or set on the histogram: drag its edges for the contrast, or its middle for the brightness. The automatic ones leave out the edges of the detector if the header has DATASEC. **Local**, in the menu of the cuts, makes the automatic ones follow the part of the image in sight, and turning it off keeps them.
- Linear, square root, asinh and logarithmic stretch, and ten colour maps: grey, heat, and Viridis, Inferno, Magma, Plasma, Cividis, Cool, Blues and Coolwarm of matplotlib.
- **Coordinate grid** (⌥⌘G) and arrows to the north and the east (⌥⌘N), by the coordinates in the header with their distortions.
- **North up** (⌥⌘U) shows images as they are on the sky, with the north up, the east to the left and no distortions. The pixels themselves are not resampled, and all that is measured is still of those in the file.
- Two-dimensional spectra have an axis of wavelengths along their side, and the wavelength under the pointer, when the header tells them. Spectral lines, and the absorption bands of the atmosphere, can be marked over them.

The inspector on the right, opened by its button in the title bar or by ⌥⌘I, has an overview over the header: the object, the size and the type of the data, the telescope, filter and exposure, and the centre, field of view, pixel scale and orientation on the sky. Under it are the statistics of all the pixels of the plane shown, and the header itself. **View → Show Header** (⇧⌘I) opens the header of any HDU in a window of its own, which stays when another one is selected, so headers can be compared.

### Several images together

Similar images in different files are found by the names, order, sizes and coordinates of their HDUs, and make a **group**. Those grouped with the selected one have filled circles in the list on the left: click a circle to remove an image, or to add another one. The buttons over the list, and the **View** menu, show the group in different ways:

- **Blinking** (⌘B) shows the images one after another; ⌘] and ⌘[ go through them by hand.
- **Tiles** (⌘T) show them side by side. Click one for the controls to be for it. With Match on they move together, and the pointer, the line or the circle of one is seen in all of them, with the values there.
- **RGB** (⌥⌘R) makes a single colour image of three. The one with the longest wavelength is red, by the filters in the headers or by the names of the files, and any other can be chosen for each colour; of two images, one is both green and blue. Click the name of a colour for the cuts and the stretch to be for its image. **Keep Colours**, in the menu of the stretch, stretches the three together by their mean brightness, as Lupton et al. (2004) do for SDSS: bright stars keep their colours, instead of turning white. The status bar has the values of all three.
- **Match** (**View → Match Images**) keeps the images at the same place and zoom: by the sky, turned and scaled as the one shown, or by pixels. They are not resampled, so their pixels need not be the same. It is off at first, each image being seen on its own, and is always on for RGB.

Each image has its own cuts, stretch and colours; **View → Use Cuts and Colours for Group** gives those of the selected one to the others. Profiles along the same line, or around the same source, are plotted together for tiles that are matched and for RGB; **Normalise** brings them to the same level.

<img src="Screenshots/tiles.png" alt="M51 in the ultraviolet, blue, red and infrared side by side, with the profiles along the same line through both galaxies">

### Corrections

**Corrections** in the inspector change the pixels before anything else is done with them, and never the file. Cuts, profiles, statistics and saved pictures are then of the corrected pixels, and the value of the file is shown next to the corrected one.

- **Crop** leaves out what is outside DATASEC, or margins given by hand, the other pixels keeping their positions.
- A **dark** or a bias, and a **flat**, are taken from files, of the size of the image or trimmed already, with the HDU of the same number or name if there are several. The flat is divided by its median.
- **Background** subtracts a smooth background, as of vignetted images, found by SEP-X in cells of a chosen size. Objects as large as a cell go with it.
- **Smooth or bin** averages the noise away, by a Gaussian or in squares of pixels, which keep their positions.

A button over the image turns them off and on, and **View → Use Corrections for Group** makes them for the other images too.

### Measuring

- **Line cut**: values along a line, which may be averaged over a width. Along a two-dimensional spectrum they are plotted by wavelength.
- **Radial profile**: centred on the source, with a Moffat fit. Option-click takes the point as it is. What is measured in the circle is in **Circle** of the inspector, to be copied, and **Plot** there hides the profile without removing the circle.
- **Objects** in the inspector finds stars and galaxies with SEP-X, over a threshold in the noise of the background around, and marks them. They are looked for in the corrected pixels before smoothing. A table of their positions, fluxes and shapes appears under the image in the list on the left, as all those made from it do, to be sorted, filtered, plotted and saved as any other.
- **Find PSF**, once objects are found, tells what a star looks like in each place of the image: its light there and at the edges, the FWHM, the elongation and the mean profile. It is built by the method of STDPipe, from the brighter stars that are not saturated, with their neighbours subtracted, and changes over the image as a polynomial, whose degree is chosen by the stars themselves or by hand. **Mark** shows the stars that it was found by, with a table of them.
- **Subtract fitted objects** shows the image without the light of the objects as the PSF has it, to see how well it fits and what is left, and **Detect Again** looks for more objects there, as stars too close to brighter ones, and fits them all together (`PASS` tells when each was found). The image can be saved like that too.
- Fluxes of the objects, with errors and instrumental magnitudes, are in circles of the same radius for all (`_APER`), which may follow the typical FWHM, and in ellipses of 2.5 Kron radii (`_AUTO`, as of Source Extractor), which have almost all the light. Once the PSF is found, they are measured by it too (`_PSF`), the stars that overlap being fitted together, with their positions and the quality of the fit: this is better in crowded fields and for faint stars, but not for galaxies. The errors have the noise of the background, and that of the objects if the gain is known.

<img src="Screenshots/image.png" alt="M51 with the radial profile of a star, and what is measured in the circle in the inspector">

### Calibration

**Calibration** in the inspector finds the photometric zero point of an image by the stars of a catalogue: synthetic photometry of Gaia DR3 for U B V R I, Pan-STARRS or SkyMapper for g r i z y, SDSS for u, Gaia, 2MASS, or any table that is open. The band is that of the filter in the header, if it is a known one.

- The fit, which is that of STDPipe, has a colour term, and the zero point may change over the image. A flux offset, for a background that is not quite right, and a non-linearity can be looked for too. Stars too close to others are left out.
- It tells what the magnitudes measured are in the system of the catalogue, their scatter, and the depth of the image.
- The residuals are plotted against the magnitude and the colour: click a point to go to its star. **Map** has the residuals, the zero points or the distances to the catalogue over the image, and **Depth** the signal over the noise of everything found, with the limits.
- The stars have a table in the window too, and **Mark → All Objects** gives one of everything found with their magnitudes (`MAG_CAL`, without the colour term). The circle over the image then tells the magnitude of its source.

**Fluxes** chooses what the magnitudes are measured by: the circles of **Objects**, or the PSF, which is found first if it is not known. The zero point is for one of them only, so the magnitude of a source is measured in the same way, whatever the size of the circle over it; the aperture is a line in its plot.

<img src="Screenshots/calibration.png" alt="The open cluster M67 with the stars used for the calibration marked, their residuals against the magnitude, and the zero point in the inspector">

## Spectra and light curves

These are recognised by the axes of an image or the names of the columns, and can be shown as the image or the table they are as well:

- 1D images with linear or logarithmic wavelengths, IRAF multispec, and tables with wavelengths and fluxes
- X-ray spectra
- light curves: tables with times and magnitudes, fluxes or counts. Magnitudes are preferred where there are both, but for those of Kepler and TESS. **Dates** shows the times as dates of the calendar, if it is known what they are counted from

Spectra have markers of common lines, shifted by a velocity or a redshift, and of the absorption bands of the atmosphere. They are also chosen in **View → Spectral Lines**, where, or in Settings, more sets can be added: hot and cool stars, supernovae, weaker forbidden lines, ultraviolet resonance lines, diffuse interstellar bands, the night sky and comparison lamps. The last two stay in place whatever the redshift.

- **Continuum** in the inspector finds the smooth level of a spectrum without its lines and the absorption bands of the atmosphere, and shows the spectrum divided by it, or with it subtracted. It goes where most of the points are, or over them, for stars full of absorption lines, and may be made more or less smooth.
- **Find Lines** finds the lines in emission and in absorption over that continuum, above a threshold in sigma, and fits all of them, those that overlap together. They join the lines fitted by hand. Double-click a line in the list to zoom the plot on it.
- **Redshift** compares these lines with those that stars, galaxies and quasars usually have, and suggests a few redshifts, the most likely first. Click one to move the marks there and to name the lines.
- **Fits**: drag over a line with the **Fit a Line** tool to fit a Gaussian or a Lorentzian. The position, width, height, flux and equivalent width, with their errors, are in the inspector, to be copied all at once. The errors are from the scatter of the points, and allow for noise that neighbouring points have in common after resampling. Two or three blended lines can be fitted together over a common continuum, with the same width if wanted.
- **Velocities**: the line is identified as the closest one marked, or by hand, which gives its redshift and velocity. **Shift Marks** moves all the markers by it. The motion of the Earth is computed from the time, the position and the observatory in the header, and added if **Correct for the Earth’s motion** is on, which cannot be when the header says that it was done already.
- **Cross-Correlation** in the inspector gives the velocity by the whole spectrum instead of single lines, compared with another spectrum of the window, best of a similar star or galaxy, or with a list of lines. It is looked for within a range of velocities or of redshifts, by all that both have in common or only by the part in sight, without the absorption bands of the atmosphere. The correlation is plotted under the spectrum, with its highest peaks marked: click another one to take it. The velocity of the template, if it is known, can be typed in to be added, and **Correct for the Earth’s motion** does so for both, as far as their headers allow it.
- **Several lines** fitted one after another are kept in a list, with their mean velocity, and **Table** makes them a table under the spectrum in the list, to be saved as any other. Fitting the same line again replaces it.
- **Overplot** (⌥⌘B) plots the spectra, or the light curves, of a group together, with the axis of the selected one: wavelengths are converted between units, and between vacuum and air, and times between Julian dates and modified ones. Groups are as those of images. **Normalise** divides each by its median. **Spread** puts them one above another, in the order of the list, by as much as those in sight need not to cross: shifted, or multiplied on a logarithmic scale.
- Light curves of TESS and Kepler are known by the names that their pipelines use: SPOC, QLP, TGLC, eleanor, PATHOS, TASOC and CDIPS. Those with several columns of brightness, as `SAP_FLUX` and `PDCSAP_FLUX`, have a menu of them over the plot, which also tells the points to leave out: only with severe quality flags, as at first, with any of them, or none. Detrended ones are shown first; the choice is for all the light curves of the group. Detrending may take a part of the variations of the star too, if it changes a lot.
- Target pixel files of TESS and Kepler, and cutouts of TESScut, are shown as images: play them, choose the pixels of the star with the tool for them (a cross marks where it is by its coordinates), and see the light curve below, with the background subtracted if the pipeline has not done that: a level or a plane for each image, measured in the faint pixels or in those that you choose. A click on it goes to the image at that time. *Open Light Curve* makes it a light curve as any other, which follows the pixels chosen.
- Searches for transits by SPOC (data validation, `_dvt.fits`) are plotted with the model of the transits, and can be folded with their period by a click in the inspector.
- **Periods** of light curves are looked for in the inspector: **Find** computes the Lomb-Scargle periodogram, with up to four harmonics for shapes other than a sinusoid, and lists its highest peaks, fitted again with three harmonics: that which fits best is the first, with the error of the period. Twice the period is preferred only if its two waves clearly differ. Click one, there or in the periodogram under the light curve, or type a period. **Fold**, which is on once a period is found, plots the light curve against the phase, from -0.6 to 1.6 for a whole cycle to be in the middle, with its medians; the phase is 0 at the maximum of light, or at the minimum if chosen so, or at any time typed there. The periodogram also marks its daily aliases, those of the sidereal day if they are stronger, and, with **Window**, shows in orange what there would be of this period alone, with its harmonics and all the aliases. Light curves in several bands are searched together, each band with its own level and shape: those plotted together from several files, those with a column of filters, and those of alerts, without their limits. The same is there for any column of a table plotted against the time, where the column with the bands may be chosen.
- **BLS**, chosen there as the method instead of **Lomb–Scargle**, is for eclipses and transits, short parts of the cycle that sinusoids may miss: a dip that repeats is looked for at each period, with any duration (box least squares). Those found are fitted for the error of the period and the depth and duration of the dip, whose middle is then the phase 0. If every other dip is deeper, as in binaries of two different stars, twice the period is taken.
- **Detrend**, before the search if asked for, takes off the slow changes of the star or of the instrument, which hide shallow transits and short periods. It is a smooth curve with a knot every so often, drawn over the light curve. **Show detrended** above the plot takes it off there, which is on by itself when the light curve is folded, and brings those plotted together to the level of the selected one. Once there is a period, the trend is found together with what repeats with it, not to take a part of that. Its window still has to be at least twice as long as the period, and several times longer than the dips.
- **Period change** is for one that changes with time: **Linear**, or a polynomial of a higher order. **Fit** starts from the period chosen, follows the cycles through all of the light curve, folds it with what it finds, and gives the period in the middle and its rate, dP/dt, with their errors. The shape of the light curve is as detailed as the points ask for, up to twenty harmonics for short eclipses, or as chosen in **Shape**. It tells if a simpler change would be enough, and if the cycle count in a gap is ambiguous. Light curves plotted together, as sectors of TESS, are taken for the same shape if they are of one survey in one filter; **Same shape for all** is for the others to be so too. For eclipsing binaries, **Minima** fits it to the times of the eclipses instead, primary and secondary, each timed by itself where there are points on both of its sides, and tells the phase of the secondary ones. The plot under the light curve then has **O−C** too, how much later or earlier each segment of the data is than with a constant period, and **Period**, that of each segment by itself, both with the change fitted as a line. **Segments** is how long these are, with the same fit: shorter ones give several points within a sector of TESS. **Residuals** shows O−C from the fit instead, and the table of it, or of the minima, can be saved.

<img src="Screenshots/spectrum.png" width="49%" alt="Spectrum of a quasar with markers of spectral lines, and the lines fitted listed in the inspector"> <img src="Screenshots/spectra.png" width="49%" alt="Spectra of five stars from A0 to M7 plotted together, spread apart, with the lines of hydrogen">

<img src="Screenshots/continuum.png" width="49%" alt="The continuum of a quasar, and the lines found over it, listed in the inspector"> <img src="Screenshots/redshift.png" width="49%" alt="The narrow and broad parts of Hα with the lines of nitrogen and sulphur beside it, found and named by the redshift suggested">

<img src="Screenshots/lightcurves.png" width="49%" alt="Light curves of an eclipsing binary in three sectors of TESS plotted together, with dates along the axis"> <img src="Screenshots/dips.png" width="49%" alt="The same light curves folded with the period found by looking for dips, with two different eclipses, and the periodogram under them">

<img src="Screenshots/periodchange.png" alt="The eclipsing binary SV Cen in seven sectors of TESS, folded with a period that gets shorter, and the O−C of its primary and secondary minima from 2019 to 2026 under it">

<img src="Screenshots/pixels.png" alt="Target pixel file of WASP-121 with the pixels of the aperture outlined, and the transits of its planet in the light curve below">

## Tables

- Any number of rows, read as they are scrolled to. Click a header to sort.
- A click selects a row and a cell in it, and the left and right arrows go to its neighbours. ⌘C copies the value of the cell, with the whole of a list, or the rows if several are selected or the number of the row was clicked. A right click has both, and the values of one column in the selected rows.
- Columns can be hidden, by a right click on them or in the list of columns in the inspector. They can still be used in filters and plots. Rows are copied without them, and saved with or without.
- Filters in the [syntax of CFITSIO](https://heasarc.gsfc.nasa.gov/docs/software/fitsio/c/c_user/node101.html), such as `MAG < 18 && DEC > 0`. Names with spaces or signs in them go between dollar signs: `$B-V$ > 1`.
- Statistics of the columns of numbers, for the rows that satisfy the filter, in the inspector.
- Plots of any column against another, with logarithmic and flipped axes. Crowded points are coloured by their density, unless that is turned off with the button of the markers, which also has their size, colour and opacity. With a filter, **All points** shows the points it leaves out too, in grey behind the others.
- Histograms of columns: **Histogram** in the Y menu of the plot, or **Plot Histogram** by a right click on a column. The bins are chosen by the Freedman–Diaconis rule, or their number is given; columns of integers have bins of whole numbers. **Rebin** makes them anew for the range in sight, as when a few far values squeeze the rest together. With a filter only its rows are counted, and **All rows** shows the others behind; rows selected in the table are marked in orange. Click a bar to select its rows, and so their marks over an image, with ⌘ or ⇧ for several bars. With the filter tool, drag over a range to add it to the filter; another range of the same column replaces it. Columns of text, and of true and false, have a bar for each value, by their counts or names: the 50 most frequent ones if there are more.
- Positions from any open table, or from another file, can be marked over an image as a **catalogue**. Clicking a mark selects its row in the table, and the other way round; double-clicking it goes to that row. What is in the row is shown next to the pointer, or in the status bar if that is turned off; for the selected row it is always there.
- **Position…** in the same menu, or a right click on the image, marks single positions with a cross and a label: given in ICRS, whatever the system of the image is, by the name of an object, or in pixels. They can be edited later, or dragged with the hand tool. There may be several, together with a catalogue, and those on the sky are in all the images of the window.

<img src="Screenshots/histogram.png" alt="Histogram of the magnitudes of stars of Gaia around M67, with those that move with the cluster in blue over all the others in grey, and one bar selected">

Tables of alerts have more for the selected row:

- The light curve from the lists in its cells, by bands and with errors, forced photometry and upper limits. The forced photometry of ZTF is converted to magnitudes by the zero point of each image.
- The cutouts. Double-click one to open it as an image.

<img src="Screenshots/alerts.png" alt="A folder of ZTF alerts as a table, with the cutouts and the light curve of one of them">

## Plots

- Pinch, ⌘-scroll or turn the wheel of a mouse to zoom, scroll to move, and double-click to see everything. With the tool for zooming, drag to select a part.
- Plots of columns and of calibrations are zoomed along both axes. In the others the height follows what is in sight, unless it was chosen already. Over the labels of an axis the zoom is for that one only.
- Plots of tables and of images can be moved to windows of their own. The profile and the calibration of an image share the place under it, with tabs to switch between them.

## Online data

**File → Online Data…** (⇧⌘D) gets data for a region of the sky: that of the image in front, or one given by its position or by the name of an object, which is looked for in Sesame, MAST and NED, whichever answers.

- **Catalogues** are from VizieR. There is a list of the common ones, and any other can be given by its number, with conditions on its columns, or several of them together. What was found is marked over the image, and its table is added to the window. If one of the servers does not work, another is asked.
- **Images** are from the sky surveys: DSS, Pan-STARRS, 2MASS, WISE, and hundreds of others that can be searched, by HiPS2FITS of CDS. They join the group of the image, matched by the sky, to be blinked or put together in colour. Several can be fetched at once, and they may be asked for in exactly the same pixels as the image, with its rotation and distortions.
- **TESS** lists what MAST has for a star: light curves of SPOC, QLP and other pipelines, target pixel files, and cutouts of the full images made by TESScut, of the size chosen. For each sector there are its dates, the exposure, and the camera and the CCD that the star was on. Those selected are opened in one window, to be plotted together. MAST may take a minute or two to find the light curves; the cutouts are listed at once.
- **TAP** is for queries in ADQL to the archives (GAVO, Gaia, HEASARC, MAST, ESO and others, or any address). It lists their tables and columns, and makes a query for the region to start with.

FView uses the network only in this window, for the catalogues of the calibration, and to find an object by its name when its position is to be marked.

<img src="Screenshots/online.png" width="360" alt="The window for getting catalogues, images and tables for the region of M51">

## Saving

- **File → Save File…** (⌃⌘S, or a right click on the file in the sidebar) writes the whole file with all its HDUs, whatever is shown. This is also for those that came from the network: light curves, target pixel files and cutouts of TESS are written exactly as they came. Files of other formats and compressed ones become plain FITS files. **Save All Files…** writes those of the window into a folder, with numbers added to the names that are taken there: only those not on the disk yet, or all.
- **File → Save Table…** (⌘S) writes the rows as they are filtered and sorted, or only the selected ones, to FITS or CSV. This also converts tables of the other formats, and whole folders, to FITS. CSV has the lists in the cells as `[1.5, 2.5]`, and leaves out the cutouts.
- **File → Save Plot…** (⇧⌘S) writes a plot as it is shown to PDF or PNG, or all the values in it to CSV: of a spectrum, a light curve, a profile or columns of a table.
- **File → Save Image…** (⌥⌘S) writes an image to PNG with its cuts and colours: as in the window, with the marks over it, or whole, pixel for pixel, with undefined ones transparent. Images side by side are saved together, with their names, or only the selected one. An RGB image can be saved whole if all three have the same pixels, and as in the window in any case.
- An image with corrections can also be saved to FITS: the values of the corrected pixels, without those cropped, and with the header, where the coordinates are moved accordingly and the history tells what was done. Of a cube it is the plane shown. Binned images keep their size.

## Settings

**FView → Settings…** (⌘,) has what images and plots are first shown with: cuts, stretch and colours, the coordinate grid, the arrows and the panner, the details of marks, how fast to blink, the grid of plots, forced photometry and upper limits, and how spectra and profiles are plotted together. It also has the list of your own spectral lines, in sets, which can be filled with the extended ones, saved to a text file, and loaded from one or from a line list of IRAF, the server of VizieR to use, and whether to open files in the same window and to reopen the last windows when starting.

What is changed in a window later is for that window only, and cuts, colours, logarithmic scales, and the sizes of lines and circles for that HDU only, for as long as its file is open. So are the plots, the filter and the order of a table, the line or the circle over an image, and the lines fitted in a spectrum: they are there when coming back to it. The size of the window and its panes are remembered for the next one.

## Limitations

- FView never changes the files it shows. Pictures of the largest images, above 100 million pixels or 16384 on a side, are saved reduced.
- Tables that are not FITS are read into memory whole. For a folder of 20,000 ZTF alerts this takes about 2.5 seconds, with 3.5 GB of memory while opening and 1.5 GB after.
- Avro packets without a schema, as in the streams of Kafka, cannot be opened, nor can VOTables with their data in another file or in FITS.
- Sky coordinates are for the zenithal projections only: TAN, with SIP and TPV distortions, SIN, ARC, ZPN, STG and ZEA.

## Development

The Xcode project is made by [XcodeGen](https://github.com/yonaskolb/XcodeGen): after adding files or editing `project.yml`, run `xcodegen`. To run the tests:

```sh
xcodebuild -project FView.xcodeproj -scheme FView -derivedDataPath build/DerivedData test
```

To make a release, set `MARKETING_VERSION` in `project.yml`, run `xcodegen`, commit and push, and then push a tag with the same version:

```sh
git tag v0.1.0 && git push origin v0.1.0
```

GitHub runs the tests, builds the app and makes a draft of the release, to be checked and published by hand.

`FITSKit` has the reading and the mathematics, `App` the interface, and `Vendor/cfitsio` the sources of CFITSIO, with one bug fixed in `getkey.c`, under [their own licence](Vendor/cfitsio/License.txt), and `Vendor/sep` those of SEP-X, under [the LGPL](Vendor/sep/README). `CLAUDE.md` describes the architecture.

## Licence

FView is under the [MIT licence](LICENSE). The libraries in `Vendor` have their own.

The wavelengths of the extended sets of lines are from the NIST Atomic Spectra Database, Fan et al. 2019 (diffuse bands), Oliva et al. 2015 (OH) and the line lists of IRAF.

The screenshots have data of the Sloan Digital Sky Survey, the Digitized Sky Survey (STScI/NASA), 2MASS and GALEX, by way of HiPS2FITS of CDS; Pan-STARRS DR1, by way of VizieR; public alerts of the Zwicky Transient Facility; the composite spectrum of SDSS quasars of Vanden Berk et al. 2001; and spectra of standard stars from CALSPEC, STScI.
