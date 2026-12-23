# Windows call-test peer

This tool creates a real WebRTC offer from Windows, sends its signaling to the
Android Cobra API over the hotspot TCP link, then receives the Android
Flutter/WebRTC audio and video tracks directly over ICE. It is intended only
for a local debug build.

## Run a test

1. Install the Cobra API **debug** APK and the OrbitX debug APK on Android.
2. Grant OrbitX camera, microphone, and draw-over-other-apps access. Open
   OrbitX once, then return to the launcher or another app before testing so
   incoming calls can use the native overlay. Keep the Cobra API app installed
   and its service available.
3. Enable Android's hotspot and connect Windows to it. Find the Android
   gateway address with `ipconfig`. For the currently connected test phone it
   is `10.202.91.190`; use your phone's address if it differs.
4. From this directory, run:

   ```powershell
   go run . -cobra 10.202.91.190:45832
   ```

5. On the phone, tap **Answer** in the incoming-call overlay, then tap
   **Answer** in OrbitX. Windows prints `PROOF` lines when ICE connects and
   Android media RTP packets arrive.

Use `-duration 5m` to change the maximum test time. The default test token is
deliberately public and works only with a debug Cobra API build; it is not an
account credential. The debug test identity is private-subnet-only and can
send call signaling packets only. Production builds reject this identity.
