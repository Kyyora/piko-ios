# Piko on a jailbroken device

On a rootless jailbreak (Dopamine, palera1n) Piko can be a tweak in the App Store X, next to
NeoFreeBird's own `.deb` (`com.nfb.tweak` in Sileo), with no IPA installed. `piko-jb-update` takes
Piko out of the latest GitHub release and installs it as the package `app.piko.ios`. It reads only
`Piko.dylib` and `Piko.bundle` (about 10 MB with read-ahead) out of the ~300 MB IPA, and downloads the whole IPA only
if that fails. A launch daemon runs it every 3 hours, so a new Piko release reaches the device by
itself.

## Install

Over SSH (as `mobile`, with sudo) or in a terminal on the device:

```sh
curl -fsSLo /var/tmp/piko-jb-update https://raw.githubusercontent.com/24bit192kHz/piko-ios/main/ios/jailbreak/piko-jb-update
curl -fsSLo /var/tmp/app.piko.jb-update.plist https://raw.githubusercontent.com/24bit192kHz/piko-ios/main/ios/jailbreak/app.piko.jb-update.plist
sudo install -m 755 /var/tmp/piko-jb-update /var/jb/usr/local/bin/piko-jb-update
sudo install -m 644 /var/tmp/app.piko.jb-update.plist /var/jb/Library/LaunchDaemons/app.piko.jb-update.plist
sudo launchctl load /var/jb/Library/LaunchDaemons/app.piko.jb-update.plist   # runs it now, then every 3 hours
```

Then relaunch X. Piko's settings are under NeoFreeBird's settings → **Piko**, as in the IPA.

- Update now: `sudo piko-jb-update` (`--force` reinstalls the latest release).
- Log: `/var/jb/var/log/piko-jb-update.log`.
- An open X keeps the old Piko until it is relaunched.

## Remove

```sh
sudo launchctl unload /var/jb/Library/LaunchDaemons/app.piko.jb-update.plist
sudo rm /var/jb/Library/LaunchDaemons/app.piko.jb-update.plist /var/jb/usr/local/bin/piko-jb-update
sudo dpkg -r app.piko.ios
```

## Differences from the IPA

- Voice notes are not denoised: Piko looks for `PikoDenoise.dylib` only in the app's Frameworks.
- Piko's own update alert still offers the IPA (SideStore/AltStore). The daemon installs the same
  version within 3 hours, so tap **Not now**, or turn off Piko → **Check for updates**.
- Piko's settings are stored per app, so the tweak starts with the defaults. To bring the IPA's
  settings over, use Piko → Backup and restore.
