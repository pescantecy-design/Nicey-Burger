# NICEY BURGER POS — APK

The POS app lives in `www/index.html` and is packed into an Android app with Capacitor.
The Android project is created by GitHub Actions on every build, so you never need Android Studio.

## Build the APK on GitHub

1. Create a repo and upload everything in this folder (keep `.github/`).
2. Open **Actions → Build APK → Run workflow** (or just push to `main`).
3. When it finishes, download **NiceyBurgerPOS-debug** from the run's *Artifacts*.
4. Copy `app-debug.apk` to the phone and install it (allow installs from your file manager if asked).

## Notes

- Receipts print through Android's print dialog (pick your printer there).
- Admin backups save to the phone's **Downloads** folder.
- The APK is a debug build. For Play Store you need a signed release build.
- Change the app name in `capacitor.config.json` and the icon in `resources/icon.png` (1024×1024).
