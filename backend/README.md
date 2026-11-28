# JARVIS backend

The backend serves the iPhone conversation API and the WebRTC session setup page. It uses Node.js 22 or newer and has no package dependencies.

## Verify locally

From the `backend` directory, run `npm test`. Tests use loopback HTTP and a simulated OpenAI endpoint. They do not require credentials or incur API charges.

## Configure and run

1. Generate a unique owner token with `node -e "console.log(require('node:crypto').randomBytes(32).toString('hex'))"`. Save it in your password manager and your host's secret settings as `JARVIS_OWNER_TOKEN`. Enter that same owner token in JARVIS Settings on the iPhone.
2. Configure one persistent backend process on a host reachable from the iPhone. Keep the public address behind HTTPS with a valid certificate. Point JARVIS Settings to the HTTPS origin. Serve only the app endpoints, preserve the `X-Jarvis-Call-ID` and `X-Jarvis-Call-Max-Seconds` headers, and keep authorization headers and request bodies out of proxy logs. Allow requests up to 2 MiB and wait at least 50 seconds for responses.
3. Set `JARVIS_USAGE_FILE` to a writable file on a durable, private volume and keep the backend on one replica. The file contains allowance counters and, while a call is active, its OpenAI call ID. Start the service with `npm start` from this directory. The default listen address is `127.0.0.1:8787`. Set `HOST=0.0.0.0` when a managed host requires the service to listen on the container network.
4. After approving paid API use, provision an OpenAI project API key in the backend's secret settings as `OPENAI_API_KEY` and set `JARVIS_ENABLE_OPENAI=1`. Keep the API key only on the server. Use an OpenAI project key dedicated to this service and keep its permissions scoped to the endpoints below.

| Setting | Default | Purpose |
| --- | --- | --- |
| `JARVIS_ENABLE_OPENAI` | Disabled | Use `1` to enable upstream calls |
| `JARVIS_REQUESTS_PER_MINUTE` | 15 | Authenticated request rate per server process |
| `JARVIS_DAILY_CHAT` | 40 | Response requests per UTC day |
| `JARVIS_DAILY_SEARCH` | 10 | Search-enabled requests, also counted as a Response request |
| `JARVIS_DAILY_CALLS` | 6 | Voice session starts per UTC day |
| `JARVIS_CALL_SECONDS` | 300 | Server-side voice session limit in seconds |
| `OPENAI_CHAT_MODEL` | `gpt-5.4-mini` | Responses model with image input, reasoning, and web search |
| `OPENAI_REALTIME_MODEL` | `gpt-realtime-2.1-mini` | Realtime voice model |

Set any daily allowance to `0` to disable that feature. The backend reserves an allowance before making each upstream request. Provider errors can consume an allowance because OpenAI may already have received the request. Use the OpenAI project dashboard for actual spend. Voice media flows directly between the iPhone and OpenAI after call setup, and each call has a server-managed deadline. If the backend process is interrupted, it attempts to end the recorded call when it restarts. [OpenAI pricing](https://developers.openai.com/api/docs/pricing) · [OpenAI WebRTC](https://developers.openai.com/api/docs/guides/voice-webrtc) · [OpenAI hangup](https://developers.openai.com/api/reference/resources/realtime/subresources/calls/methods/hangup)

## HTTP endpoints

| Method and path | Request | Response |
| --- | --- | --- |
| `GET /health` | None | Server liveness |
| `GET /voice` | None | Static WebRTC page used by the native app |
| `GET /v1/usage` | Bearer token | UTC day and request allowances |
| `POST /v1/chat` | Bearer token and JSON | Answer text, source URLs, and response token counts |
| `POST /v1/realtime/call` | Bearer token and an `application/sdp` offer | SDP answer and call ID and duration headers |
| `DELETE /v1/realtime/call/{callID}` | Bearer token | Ends the active call and returns `204` |

The owner token goes in `Authorization: Bearer <token>`. Chat accepts `message`, optional `context`, up to eight `history` entries with `role` and `content`, one optional JPEG or PNG `imageDataURL`, and an optional Boolean `webSearch`. A research turn sends the current request and attachment to the model with search available and omits supplied memory and prior turns. Responses requests use `store: false`. OpenAI separately describes how it handles service data. [Responses API](https://developers.openai.com/api/reference/resources/responses/methods/create) · [API data controls](https://developers.openai.com/api/docs/guides/your-data)
