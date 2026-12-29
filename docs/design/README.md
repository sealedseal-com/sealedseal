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
