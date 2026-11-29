# Dot camera companion

The companion adds an iPhone publisher for the existing Dot call. The Shuri Shortcut starts the call as before. ChatGPT Work, saved snapshots, and the separate API assistant retain their existing entry points.

## Check the spoken path without glasses

1. Start the existing Dot call with Shuri. Leave it connected and open your owner-private Command Center in the foreground. Choose **Open private companion viewer**.
2. Tap **Start synthetic target · 60 seconds**, then **Watch fresh frames**. Ask Dot to use the JARVIS Command Center to request a fresh frame and describe the square’s color and position.
3. Tap **Move target**. Ask for another fresh frame without naming the new position. Compare both spoken answers to the viewer. The tool returns a JPEG with its source and UTC timestamp. Tap **Stop publisher** and ask for another observation. An inactive session yields no live image.
4. The original **Show sample frame** control and **get_latest_image** tool are always the labeled demo. Use **observe_companion_frame** or the previously installed **request_snapshot** tool to look at the active session.

## Use the iPhone publisher in a build containing this feature

1. Register in the **Glasses** tab and grant camera permission in Meta AI before the call. Finish any existing preview. Launch the Dot call with Shuri, then bring JARVIS to the foreground. Keep the iPhone unlocked.
2. Open **JARVIS → Dot camera companion**. On first use paste your private Command Center URL, tap **Use my private viewer**, and complete the Site’s sign-in. The app accepts only the intended Site. Tap **Pair this iPhone**. Pairing expires after two minutes.
3. Say “turn on camera.” Dot can call **request_companion_camera** (or **request_snapshot** while paired and idle). The paired phone shows the request on its next poll. Tap **Start sharing glasses for 60 seconds**. This native button also works if the spoken request cannot be routed. The phone must be awake and this screen visible.
4. Ask what is in view, move the glasses, and ask again. The camera stays active for the session. Each observation waits for a new device frame. The private viewer requests successive observations. Spoken answers depend on the Dot call actually invoking its tool.
5. Tap **Stop glasses camera**, ask Dot to stop the vision session, or leave the companion. Remote stop invalidates reads immediately and the phone stops at its next poll. Losing contact with the publisher ends local capture within seven seconds. A new session needs fresh pairing and a native Start.

The companion does not open the microphone or call the paid OpenAI API. The Site accepts authenticated, owner-scoped requests and returns no-store images. The broker uses a separate ephemeral encryption key per observation and removes the encrypted reply after the read. Images delivered to an assistant are subject to that assistant's conversation and retention settings. iOS audio routing, the signed-in WebKit flow, and camera access during a real Dot call require verification together on the phone.
