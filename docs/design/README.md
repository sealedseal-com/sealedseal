# Screen design sources

These are the source files of the screen designs whose rendered previews are in [../screens/](../screens/).

| File | Screen |
| --- | --- |
| `Main.dc.html` | Mac – file list |
| `Player.dc.html` | Mac – video player |
| `PlayerPhone.dc.html` | iPhone – full-screen player |
| `canvas.json` | Layout of the three artboards on the design canvas |

Each `.dc.html` file is plain HTML with inline CSS, so it can be read directly for exact colors, sizes, spacing and icon paths. The files reference a `support.js` runtime of the design tool they were made in; that runtime is not part of this repository, so they are a reference to read, not pages to open in a browser.

The interface text in these designs is Czech. The app ships in English and Czech.

Palette used throughout: background `#16181C`, sidebar `#111316`, player background `#0E1013`, borders `#262A31`, primary text `#E8EAED`, secondary text `#A2A8B3`, accent `#7FE3D8`.

## Icons of folders and files

Folders and files without a thumbnail have colored icons in the turquoise of the app. They are drawn in code, in `ItemIcon`, in a square of 36 units; the colors are in `Theme.ItemIcons`. No system icon is copied. Folders and files differ by shape, not only by color.

| Part | Color, gradients from the top down |
| --- | --- |
| Back of a folder, with the tab | `#4FB9B0` to `#3FA39B` |
| Front of a folder and the turned corner of a file | `#9DF0E6` to `#68D2C7` |
| Line at the upper edge of the front | white, 55 % |
| Sheet of a file | `#FBFDFD` to `#DDE5E8` |
| Sign on the sheet | `#2F9A91`, with Increase Contrast `#12635C` |

The sign tells the sort of the file: a landscape (picture), a triangle (video), the letters PDF, lines (text and documents), a zip (archive), a note (sound), three dots (other).

A folder with a picture the user chose shows it instead of the icon, drawn in `FolderPictureView` in the same units: the picture is 32 × 26 with corners of 3.2 and filled from its middle, and the icon of a folder, scaled to 0.42, stands in the bottom right corner and reaches 0.8 to the right and 1.2 below the picture. A gap of 1.6 around the small folder is cut out of the picture, so it has the color of whatever is behind, also of a selected row. Everything together has the longer side of an icon.

The icons are in the list, the grid, the results of the search, the trash, an open file without a preview, the picture under the pointer while dragging, and the folders in the sheet Move to. An icon is drawn without margins, so its longer side is that of a thumbnail in a row (36 points on iPhone and iPad, 28 on the Mac) and on iPhone and iPad it starts at the same left edge. In the grid the longer side is 72 points. The sidebar of the Mac, buttons, menus and empty screens keep the line symbols.
