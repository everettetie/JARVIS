# Set up JARVIS with ChatGPT Work

Use native ChatGPT Work as the main assistant. JARVIS opens the chosen conversation and provides deliberate image and note handoffs. This path uses the existing ChatGPT subscription and needs no JARVIS backend or OpenAI API key.

## One-time setup

### 1. Choose the JARVIS Work conversation

Sign in to the existing ChatGPT account and open the JARVIS project. Create or reuse a conversation in **Work**. In the new mobile design, expand the message box, select the model name, and choose **Work**. In the classic design, use the Chat/Work selector.

Add the contents of [JARVIS_WORK_INSTRUCTIONS.md](JARVIS_WORK_INSTRUCTIONS.md) to the project's instructions, or provide them in the chosen Work conversation. A shorter portable copy is also available under **JARVIS conversation instructions** in the app. Keep ongoing JARVIS work in that conversation and project. Describe the actual work you want done; no diagnostic prompt is needed.

Cloud Work conversations sync across web, mobile, and desktop. Their tools and permissions remain those of the selected experience. [OpenAI: Work and Codex](https://help.openai.com/en/articles/20001275-chatgpt-work-and-codex)

### 2. Save its private address in JARVIS

On ChatGPT's website, open that same Work conversation and copy its address from the browser's address bar. In **JARVIS Settings > Your ChatGPT Work conversation**, paste that private HTTPS conversation address and select **Save conversation**.

Use the address of the original conversation. **Do not create a public Share link for this setup.** A `https://chatgpt.com/share/…` link is a shared snapshot, and continuing a shared conversation creates a separate private conversation. [OpenAI: sharing conversations](https://help.openai.com/en/articles/7925741-sharing-conversations-and-scheduled-tasks-in-chatgpt)

JARVIS first asks iOS to open the address in an installed app that handles the universal link. If that is unavailable, it opens the same address in the browser. This opens a destination; it does not change a Chat conversation to Work or start Voice in an existing thread. [Apple: universal links](https://developer.apple.com/documentation/uikit/uiapplication/openexternalurloptionskey/universallinksonly)

### 3. Use Voice inside Work

Open the saved conversation and select its **Voice** control. Allow microphone access and choose a voice if ChatGPT requests them. Use the glasses as the iPhone's connected Bluetooth audio device.

In **ChatGPT Settings > Voice**, enable **Background conversations** to continue a supported call while using another app or after locking the phone. **Start with Voice** can start Voice when opening a new or empty conversation; it does not establish automatic Voice startup for the saved, nonempty JARVIS thread. [OpenAI: Voice](https://help.openai.com/en/articles/20001274-chatgpt-voice)

An action needing approval on mobile must be approved using ChatGPT's on-screen controls. Voice and Work usage count against the account's allowances. Work uses the same task pricing for spoken and typed requests, and a running task can continue in text after the call ends. [OpenAI: Work permissions and usage](https://help.openai.com/en/articles/20001275-chatgpt-work-and-codex)

## Daily use

1. Select **Open my Work chat** on JARVIS Home, or use its **Open my JARVIS chat** Shortcut action.
2. Select **Voice in that Work conversation**.
3. Give the task and keep discussing it. Review deliverables and any approval requests in the same chat.

For example: “Research the options for this project, make a short comparison, and tell me when the draft is ready.” The instructions ask ChatGPT to execute available tools and report real task state. They do not give a conversation tools that it lacks.

## Work on the already paired Windows PC

Keep the existing pairing. When work needs the Windows computer, open the intended desktop task through ChatGPT's **Remote/Codex** surface on the iPhone and select **Start voice chat** there. Keep the host online with its app running. Permissions for the task and computer still apply. [OpenAI: remote connections](https://learn.chatgpt.com/docs/remote-connections)

The desktop Voice path, including supported paired iOS access, documents separate task delegation and returning progress, blockers, and results during the conversation. It can use the selected task's context and tools. The cloud Work link saved in JARVIS and a paired desktop task are separate destinations. [OpenAI: desktop and remote Voice](https://learn.chatgpt.com/docs/features/voice)

## Add Apple Shortcuts

Create a shortcut named **Open JARVIS** and add JARVIS's **Open my JARVIS chat** action. Run it from Siri or assign it to the iPhone's Action button. Opening an app may require unlocking the phone. [Apple: run shortcuts with Siri](https://support.apple.com/guide/shortcuts/run-shortcuts-with-siri-apd07c25bb38/ios)

Other actions can be stacked before or after it. For example, **Dictate Text > Save a JARVIS idea > Open my JARVIS chat** saves a note locally and then opens the chosen conversation. Saving the note does not automatically attach it to ChatGPT.

| JARVIS action | Result available to the shortcut |
| --- | --- |
| **Open my JARVIS chat** | Opens the saved conversation; no task or call result is returned. |
| **Capture JARVIS snapshot** | Captures and returns a fresh JPEG file while JARVIS is open. Glasses registration and camera permission are required. |
| **Get latest JARVIS snapshot** | Returns the most recent saved JPEG without turning on the camera. Reports an error when no snapshot has been saved. |
| **Get JARVIS instructions** | Returns portable conversation instructions as text. |
| **Get recent JARVIS ideas** | Returns up to ten local Inbox entries as text. |
| **Save a JARVIS idea** | Saves the supplied text locally and confirms the save. |

These output types allow useful stacks such as **Get recent JARVIS ideas > Copy to Clipboard** or **Capture JARVIS snapshot > Share**. Review and send the output in the desired ChatGPT conversation.

If an existing shortcut already launches the ChatGPT experience you want, enter its exact name under **Settings > Optional voice shortcut**. JARVIS Home then offers **Run my voice shortcut**. It uses Apple's documented `shortcuts://run-shortcut?name=…` mechanism with a URL-encoded name. This runs the saved shortcut; it is not an additional Work or Voice target parameter. [Apple: run a shortcut using a URL](https://support.apple.com/guide/shortcuts/run-a-shortcut-from-a-url-apd624386f42/ios)

Do not append a generic ChatGPT **Voice** action expecting it to inherit the Work thread opened by the preceding action. That destination behavior is not established by the observed action settings or the official documentation. The reliable starting point remains Voice selected inside the intended Work conversation.

### JARVIS Look: ask about a glasses snapshot

Create a shortcut named **JARVIS Look** with these actions:

1. Optionally add **Dictate Text** to capture your question. If you prefer a fixed question, skip this action and use text such as “Describe what is in this image and tell me what needs my attention.”
2. Add **Capture JARVIS snapshot**. This opens JARVIS, captures a fresh still from the registered glasses, and returns a JPEG file. Keep the iPhone awake and JARVIS open until capture finishes.
3. Add the ChatGPT image-question action available on your phone, such as **Ask ChatGPT about an image with a prompt**. Use the JPEG output from **Capture JARVIS snapshot** as the image, and select the output of **Dictate Text** as the question, or enter the fixed question. Select these earlier action outputs explicitly in Shortcuts; the capture step's output is the image, not the dictated question.
4. If that ChatGPT action returns answer text to Shortcuts, add **Speak Text** and give it that answer. If the action presents its response only in ChatGPT, use the response there and omit this final action.
5. Save **JARVIS Look** and run it from Siri or the Action button when you want to ask about a view.

The ChatGPT action names above come from the actions available on this iPhone. Its exact field labels and returned-answer behavior depend on the installed ChatGPT action; the recipe does not assume hidden parameters. Use **Get latest JARVIS snapshot** in place of the capture action when you intentionally want to ask about the saved still.

This is a separate, on-demand image question. The recipe does not configure continuous vision or target an existing Voice call. It uses the ChatGPT app's action and the account's available access, with no JARVIS API backend required.

## Share a glasses snapshot

Complete the existing glasses registration and camera permission flow in JARVIS's **Glasses** tab. With the glasses connected, choose **Share snapshot**, or select **Capture a glasses snapshot** on JARVIS Home. JARVIS captures a fresh image, saves that explicit capture locally with its timestamp, and opens the iOS share sheet. Use **Share saved snapshot** to share that same capture later.

Choose ChatGPT and review the image and destination before sending it. If the share destination opens a new conversation, attach the saved snapshot to the intended Work chat instead. A snapshot action that returns an image can also feed the next image-consuming action in Shortcuts. Neither route silently uploads a frame to the current Voice call.

Camera preview runs while JARVIS is active and stops when leaving or locking the app. A saved snapshot is a still image from its capture time, not continuing camera access.

## Optional Dot

Dot can be added independently when available to the account. Its documented **Open your dot** Shortcut action has a **Call** mode. JARVIS's main setup does not depend on it, and changing Dot access does not change the local saved Work address or inbox. [OpenAI: Dot channels and shortcuts](https://learn.chatgpt.com/docs/dots/channels)

## What this integration establishes

JARVIS can open the saved conversation and hand off explicitly shared content. Native ChatGPT performs the work through the tools available in that conversation. The app does not receive the ongoing native Voice transcript, inject background results into a live call, or turn a URL-open callback into proof that an agent started. Native Work and paired desktop Voice provide their own task execution and progress reporting.

Product behavior and source links reviewed on November 28, 2026. Rollouts, plan access, and app controls can change.
