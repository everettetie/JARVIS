# JARVIS

JARVIS is an iPhone companion for using ChatGPT with Meta glasses. The main path opens a saved ChatGPT Work conversation, where ChatGPT handles voice, connected apps, and authorized tasks. The iPhone app provides the launch point, a local idea inbox, and an explicit glasses snapshot handoff.

## Start here

Use the existing ChatGPT account and JARVIS project. Follow [ChatGPT Work setup](docs/CHATGPT_WORK_SETUP.md) once to save the private conversation address and add the [JARVIS instructions](docs/JARVIS_WORK_INSTRUCTIONS.md).

For daily use, open the saved conversation from JARVIS and select **Voice inside that Work conversation**. Connect the glasses as the iPhone's Bluetooth audio device. ChatGPT owns the voice session; JARVIS does not need an API key or a running backend for this path.

Opening a saved link targets the conversation. It does not guarantee that Voice starts automatically. Native ChatGPT handles its own account, plan limits, tool permissions, and approvals. See OpenAI's [Work guide](https://help.openai.com/en/articles/20001275-chatgpt-work-and-codex) and [Voice guide](https://help.openai.com/en/articles/20001274-chatgpt-voice).

## What is included

| Part | Behavior |
| --- | --- |
| Saved ChatGPT conversation | Opens the configured private HTTPS conversation URL, trying the native app first and falling back to the browser. |
| Apple Shortcuts | Opens the saved JARVIS chat, saves an idea locally, and exposes supported snapshot actions. |
| Glasses snapshot | Captures a requested image from a connected, authorized glasses session, saves it locally, and offers the iOS share sheet. The user chooses the receiving app. |
| Local inbox and memory | Keeps content in the JARVIS app until the user explicitly exports or shares it. |
| Optional API assistant | A separate, opt-in conversation and Realtime backend. It is off by default and is not needed for ChatGPT Work. |

The snapshot handoff sends an image only when shared. It does not stream the glasses camera into ChatGPT or inject an image into an ongoing Voice call. A local JARVIS item is not automatically available to ChatGPT.

## Build and install

Use the existing Xcode installation and signing workflow for this app:

1. Install **Xcode 27 or newer with Swift 6.4 or newer**, then open `JARVIS.xcodeproj`.
2. Select the shared **JARVIS** scheme and the existing development team under **Signing & Capabilities**. Preserve the existing bundle identifier and Meta registration configuration.
3. Select the connected iPhone and use **Product > Run** to install the app. The deployment target is **iOS 26.2**.
4. For the existing TestFlight distribution, use the Xcode Cloud release path below, or archive the same signed target through the existing Xcode distribution workflow.

The project pins [Meta Wearables Device Access Toolkit for iOS](https://github.com/meta/meta-wearables-dat-ios) to **1.1.0**, revision `2c772e03e6a2e74282ac6564c2424acf6e58d8f0`. Its checked-in binary interfaces use Swift 6.4, which is why a newer compiler is required even though the project was originally created with Xcode 26.3. Keep `Package.resolved` with the project. Physical glasses features require Meta registration, permissions, and compatible hardware.

### Release through the existing Xcode Cloud workflow

Use the existing Apple account, JARVIS app record, workflow, and TestFlight group:

1. Sign in to **App Store Connect**, open **JARVIS > Xcode Cloud**, and edit the existing distribution workflow.
2. In **Environment**, choose an available stable **Xcode 27 or newer** with **Swift 6.4 or newer**, and a compatible macOS version. Save the workflow. The older Xcode 26 compiler cannot import the pinned Meta framework interfaces. [Apple: workflow environment](https://developer.apple.com/documentation/xcode/xcode-cloud-workflow-reference)
3. Keep the **JARVIS** scheme's iOS **Archive** action configured for distribution. In **Post-actions**, use the existing TestFlight distribution action and select the existing tester group. Preserve the app's signing and bundle identifier. [Apple: TestFlight distribution](https://developer.apple.com/documentation/xcode/distributing-your-xcode-cloud-builds-through-testflight)
4. After the changes are merged into **main**, start a build of **main** in that workflow, or let its existing main-branch trigger start it. Use the merged revision for the release.
5. Let the archive, App Store Connect processing, and TestFlight post-action finish. Install the new build from JARVIS's existing entry in TestFlight once it is available to the group.

These steps configure and run the signed release in the existing Apple account. The GitHub simulator workflow below does not change Xcode Cloud settings or publish to TestFlight. A release is complete only when Apple shows the processed build available to the intended tester group.

### Build gate

[The iOS workflow](.github/workflows/ios-build.yml) uses GitHub's documented [`xcode-27` runner](https://github.com/actions/runner-images/blob/main/images/macos/xcode-27-arm64-Readme.md). It selects the latest installed stable Xcode, verifies the compiler and simulator SDK, resolves the pinned packages, and builds the shared scheme for the iOS Simulator without signing.

The job has a 25-minute limit and cancels superseded runs. It requires no configured signing secrets or OpenAI credentials. GitHub Actions usage follows the repository owner's [included minutes and runner pricing](https://docs.github.com/en/actions/reference/runners/github-hosted-runners).

To run the same unsigned build on a Mac with the required Xcode selected:

```sh
xcodebuild \
  -project JARVIS.xcodeproj \
  -scheme JARVIS \
  -configuration Debug \
  -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' \
  -derivedDataPath /tmp/JARVISDerivedData \
  -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY='' \
  build
```

This gate checks compilation and linking. It does not verify physical glasses, Bluetooth routing, a ChatGPT account session, or native Voice startup. A successful simulator build is not an installable iPhone or TestFlight package.

## Costs and optional integrations

The default flow uses the existing ChatGPT subscription and its usage limits. It does not call the OpenAI API. Leave the alternate API assistant disabled unless separately choosing to operate that service; its setup and spending controls are documented in [backend/README.md](backend/README.md).

Dot is optional. The saved Work conversation, local inbox, and snapshot handoff do not require Dot. See the setup guide for the separate paired-PC route when a task needs tools on the already connected Windows computer.
