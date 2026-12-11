Tracking Window website, ready for Cloudflare Pages

1. Copy the app's disk image into this folder:
     cp ~/Documents/Tracker/dist/Tracking-Window-1.5.0.dmg .
   (The download buttons point to that exact file name. If you release a new
   version, update the name in index.html too.)

2. Deploy this folder. Either:
   - Cloudflare dashboard: Workers & Pages > Create > Pages > Upload assets,
     name the project (for example claude-taskbar), and drag in this folder.
   - Or from Terminal:
       npx wrangler pages deploy . --project-name claude-taskbar

The site is live at https://trackingwindow.com (custom domain on the Cloudflare Pages project claude-task-tracker; also https://claude-task-tracker.pages.dev).
