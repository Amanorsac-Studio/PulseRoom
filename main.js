const { app, BrowserWindow, shell, ipcMain } = require('electron');
const path = require('path');
const license = require('./license/client');

/* ---------- DevTools, deliberately gated ----------------------------
   This has to work in a PACKAGED build, because the question it exists
   to answer - what six blurred glass layers cost during a scroll - can
   only be measured where the app actually ships. A dev run and a
   browser tab both lie about it.

   It is therefore NOT on by default once packaged. preload.js exposes
   the licence bridge to the renderer, so a customer build that hands
   out an inspector on F12 is something we would have to explain later.
   Two ways in, both deliberate:

     - any unpackaged run (npm start)
     - PULSEROOM_DEVTOOLS=1 in the environment

   Neither is reachable by accident from a Start Menu shortcut, and
   neither survives being handed to someone as a file or a shortcut.
   -------------------------------------------------------------------- */
const DEVTOOLS_ALLOWED =
  !app.isPackaged ||
  process.env.PULSEROOM_DEVTOOLS === '1';
/* The --devtools argv flag was removed before the signed builds shipped. A
   flag is the first thing a curious buyer tries, and it travels: it survives
   a shortcut's Target field, a pinned taskbar item and a dragged-on file.
   An environment variable has to be set deliberately, which is the whole
   point - this exists to measure our own paint cost, not to be found. */

function wireDevTools(win) {
  if (!DEVTOOLS_ALLOWED) return;

  win.webContents.on('before-input-event', (event, input) => {
    if (input.type !== 'keyDown') return;

    const wants =
      input.key === 'F12' ||
      (input.key.toLowerCase() === 'i' && input.shift && (input.control || input.meta));
    if (!wants) return;

    event.preventDefault();
    const wc = win.webContents;
    if (wc.isDevToolsOpened()) {
      wc.closeDevTools();
      return;
    }
    /* Detached, not docked. Docking resizes the window, which reflows the
       layout being measured - the numbers would then describe a window
       nobody uses. */
    wc.openDevTools({ mode: 'detach' });
  });

  console.log('[PulseRoom] DevTools enabled - F12 or Ctrl/Cmd+Shift+I');
}

function createWindow() {
  const win = new BrowserWindow({
    width: 1280,
    height: 840,
    minWidth: 980,
    minHeight: 660,
    backgroundColor: '#0c0e12',
    autoHideMenuBar: true,
    title: 'PulseRoom',
    icon: path.join(__dirname, 'icon.png'),
    webPreferences: {
      contextIsolation: true,
      nodeIntegration: false,
      preload: path.join(__dirname, 'preload.js')
    }
  });

  win.loadFile('index.html');

  wireDevTools(win);

  // Push license changes to the window. Section 7: the interface follows the
  // flag, so the window is told rather than asked to poll.
  const unsubscribe = license.onChange(snapshot => {
    if (!win.isDestroyed()) win.webContents.send('license:changed', snapshot);
  });
  win.on('closed', unsubscribe);

  // Open external links in the system browser, not inside the app
  win.webContents.setWindowOpenHandler(({ url }) => {
    shell.openExternal(url);
    return { action: 'deny' };
  });

  return win;
}

// License Integration Standard section 4: the window never talks to the
// license server. It asks the main process, which owns the key, the proof and
// the only network call.
ipcMain.handle('license:get', () => license.snapshot());
ipcMain.handle('license:activate', (_event, key) => license.activate(key));
ipcMain.handle('license:deactivate', () => license.deactivate());

app.whenReady().then(() => {
  createWindow();

  // Not awaited: section 7 unlocks immediately from a stored proof and
  // heartbeats afterwards, so a slow or absent network must never delay the
  // window appearing.
  license.start();

  app.on('activate', () => {
    if (BrowserWindow.getAllWindows().length === 0) createWindow();
  });
});

app.on('window-all-closed', () => {
  if (process.platform !== 'darwin') app.quit();
});

// Section 7: hourly while the app is open.
app.on('before-quit', () => license.stopHeartbeat());
