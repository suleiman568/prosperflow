# Release signing (Android)

Release builds are signed with your own **upload key**, not the debug key.
The key and its passwords never go in git. The build reads them from
`android/key.properties`, which is gitignored (so are `*.jks` and
`*.keystore` files).

If `android/key.properties` is missing, `flutter build apk --release` and
`flutter build appbundle` stop with an error. `flutter run` (debug) still
works without it.

> **⚠ Losing this key means you can't update the app.** Android only installs
> an update if it is signed with the same key as the app already on the phone.
> Without the key, every tester has to uninstall (and lose anything that
> wasn't synced) to get a new version. Once ProsperFlow is on Google Play with
> Play App Signing, Google can reset a lost upload key, but that takes days
> and doesn't help phones that installed the APK directly. Back it up.

## 1. Create the key (Windows, once)

Open **PowerShell** and run these one at a time.

Make a folder for the key, **outside** the project folder:

```powershell
mkdir $env:USERPROFILE\prosperflow-keys
```

Create the key. `keytool` comes with Android Studio:

```powershell
& "C:\Program Files\Android\Android Studio\jbr\bin\keytool.exe" -genkeypair -v -keystore "$env:USERPROFILE\prosperflow-keys\upload-keystore.jks" -storetype JKS -keyalg RSA -keysize 2048 -validity 10000 -alias upload
```

If PowerShell says the path doesn't exist, run `flutter doctor -v`, find the
line `Java binary at: ...\java.exe`, and use `keytool.exe` from that same
folder instead.

It asks for:

- **A keystore password.** Make it strong and write it down now. Nothing is
  shown while you type; that's normal.
- Your name, organisation, city, state, country code (e.g. `NG`). Any honest
  values are fine.
- At the end it may ask for a key password. Press Enter to use the same one.

You now have `C:\Users\<you>\prosperflow-keys\upload-keystore.jks`.

## 2. Create `android/key.properties`

In the project's `android` folder, create a file named `key.properties`
(not `key.properties.txt`; in Notepad choose *Save as type: All files*):

```properties
storePassword=YOUR_PASSWORD
keyPassword=YOUR_PASSWORD
keyAlias=upload
storeFile=C:/Users/YOUR_WINDOWS_NAME/prosperflow-keys/upload-keystore.jks
```

Use **forward slashes** `/` in `storeFile`. Backslashes break it.

Check git can't see it. From the project folder:

```powershell
git status
```

`key.properties` must **not** appear in the list. If it does, stop and ask
before committing anything.

## 3. Back it up in two places

Back up both the `.jks` file and the password:

1. **The `.jks` file:** copy `upload-keystore.jks` to a USB drive you keep at
   home **and** to your Google Drive (or another cloud account you'll still
   have in five years).
2. **The password:** keep it in a password manager, or on paper somewhere
   safe. Don't keep it in the same cloud folder as the `.jks` file.

Test the backup once: copy the file back from Google Drive to a temporary
folder and run

```powershell
& "C:\Program Files\Android\Android Studio\jbr\bin\keytool.exe" -list -v -keystore "PATH_TO_THE_COPY.jks"
```

If it asks for the password and then shows `Alias name: upload`, the backup
works.

## 4. Build

First raise the number after the `+` in the `version:` line of `pubspec.yaml`,
if the last build you installed has the same number. A crash report shows this
number, and it is how you tell which version crashed. Android refuses to
install a lower number over a higher one, so an old APK can't be put back over
a new one. See *If a new build won't open* below for the way back.

Write down the number and the code it was built from:

```powershell
git log -1 --format=%h
```

The build needs your Sentry key (the DSN), or crash reports are silently off.
Keep it in a file **outside** the project folder. Do this once: in Notepad,
save this as `prosperflow-sentry.json` in `C:\Users\<you>`, with *Save as type:
All files*:

```json
{"SENTRY_DSN": "PASTE_YOUR_DSN_HERE"}
```

Then, for every build:

```powershell
Test-Path "$HOME\prosperflow-sentry.json"
flutter build apk --release --dart-define-from-file="$HOME\prosperflow-sentry.json"
```

The first line must say `True`. If it says `False`, fix the file first.

After installing, open **Manager PIN** in the app. It must say **Crash reports
are on**. Tap **Send test report** with the internet on, then look for
`test_report` in Sentry.

The APK is in `build\app\outputs\flutter-apk\app-release.apk`.

### If a new build won't open

**Don't uninstall, and don't clear the app's data.** Either one deletes every
sale that hasn't been backed up. Instead, build the last version that worked
again, with a higher number, and install it over the broken one. The data
stays on the phone.

Say the broken build is number 2 and the last good code is `2dd6968`:

```powershell
git switch --detach 2dd6968
flutter pub get
flutter build apk --release --build-number=3
git switch main
```

- `--build-number` must be higher than the broken build's. It is used instead
  of the number in `pubspec.yaml`.
- Add `--dart-define-from-file=...` only if that code has build number 2 or
  higher in its own `pubspec.yaml`. Older code can put customers' names in
  crash reports.
- The next build after this one needs a higher number again, here 4.

**Check first if the broken build changed the phone's database** (the
`schemaVersion` number in `lib/src/data/db/app_database.dart` went up). Older
code is not tested on a newer database, so try it on a spare phone or get it
checked before using it on one with unsynced sales. Any release that raises
that number needs its way back tested before it goes on a real phone.

## 5. Switching phones from the old debug-signed build (one time)

Phones that have the old build (signed with the debug key) will refuse the
new APK with *"App not installed"* or *"package conflicts"*. They need one
uninstall and reinstall. After this, updates install over the top as normal.

On **each** phone, in this order:

1. Open ProsperFlow while connected to the internet.
2. Wait until the home screen says **"✅ Backed up …"**. If it says
   **"🕓 … waiting to sync"** or there's a stuck item, don't continue: fix that
   first, or anything not synced is lost when you uninstall.
3. Optional extra safety: export a PDF or CSV report from Reports and send it
   to yourself.
4. Uninstall ProsperFlow (long-press the icon, *Uninstall*).
5. Install the new `app-release.apk`.
6. Log in with the same account. Your data comes back from the cloud.
