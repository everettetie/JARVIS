import assert from 'node:assert/strict'
import { randomBytes } from 'node:crypto'
import { mkdtemp, readFile, rm, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import test from 'node:test'
import { createJarvisServer, loadConfig } from './server.mjs'

const ownerToken = randomBytes(32).toString('hex')
const offer = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
const answer = 'v=0\r\nm=audio 9 UDP/TLS/RTP/SAVPF 111\r\n'
const answerLocation = '/v1/realtime/calls/rtc_test'
const unauthorized = { Authorization: 'Bearer invalid' }

async function fixture(t, fetchImpl, overrides = {}) {
  const directory = await mkdtemp(join(tmpdir(), 'jarvis-test-'))
  t.after(() => rm(directory, { recursive: true, force: true }))
  return {
    fetchImpl,
    config: {
      ...loadConfig({
        JARVIS_OWNER_TOKEN: ownerToken,
        JARVIS_ENABLE_OPENAI: '1',
        OPENAI_API_KEY: 'mock-upstream-only',
        JARVIS_USAGE_FILE: join(directory, 'usage.json'),
      }),
      ...overrides,
    },
  }
}

async function connect(t, { config, fetchImpl }) {
  const { server, endActiveCall } = createJarvisServer(config, { fetchImpl })
  const close = async () => {
    if (!server.listening) return
    await endActiveCall()
    await new Promise(resolve => server.close(resolve))
  }
  t.after(close)
  await new Promise(resolve => server.listen(0, '127.0.0.1', resolve))

  function request(path, { headers, ...options } = {}) {
    return fetch('http://127.0.0.1:' + server.address().port + path, {
      ...options,
      headers: { Authorization: 'Bearer ' + ownerToken, ...headers },
    })
  }

  return {
    close,
    request,
    chat: body => request('/v1/chat', {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body),
    }),
    startCall: () => request('/v1/realtime/call', {
      method: 'POST', headers: { 'Content-Type': 'application/sdp' }, body: offer,
    }),
  }
}

test('rejects invalid auth, serves locked-down voice page, and disables OpenAI by default', async t => {
  assert.throws(() => loadConfig({ JARVIS_OWNER_TOKEN: 'a'.repeat(64) }), /randomly generated/)
  assert.equal(loadConfig({ JARVIS_OWNER_TOKEN: ownerToken, OPENAI_API_KEY: 'ignored' }).enabled, false)

  const api = await connect(t, await fixture(t, () => assert.fail('unexpected upstream call'), { enabled: false }))
  const rejected = await api.request('/v1/usage', { headers: unauthorized })
  assert.equal(rejected.status, 401)
  assert.equal(rejected.headers.get('www-authenticate'), 'Bearer')

  const voice = await api.request('/voice', { headers: unauthorized })
  assert.equal(voice.status, 200)
  assert.match(voice.headers.get('content-security-policy'), /script-src 'sha256-/)
  assert.match(voice.headers.get('content-security-policy'), /connect-src 'none'/)
  assert.match(voice.headers.get('permissions-policy'), /microphone=\(self\)/)
  assert.match(await voice.text(), /<!doctype html>/i)
  assert.equal((await api.chat({ message: 'Hello' })).status, 503)
})

test('formats multimodal chat, validates citations and only adds search for explicitly requested turns', async t => {
  const upstream = []
  const api = await connect(t, await fixture(t, async (url, options) => {
    assert.equal(url, 'https://api.openai.com/v1/responses')
    assert.equal(options.headers.Authorization, 'Bearer mock-upstream-only')
    upstream.push(JSON.parse(options.body))
    return Response.json({
      output: [{ type: 'message', content: [{ type: 'output_text', text: 'Answer', annotations: [
        { type: 'url_citation', url: 'https://example.com/docs', title: 'Docs' },
        { type: 'url_citation', url: 'javascript:alert(1)', title: 'Unsafe' },
      ] }] }],
      usage: { input_tokens: 10, output_tokens: 3, total_tokens: 13 },
    })
  }))

  const photo = 'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+/fWQAAAAASUVORK5CYII='
  const payload = {
    message: 'What do you see?',
    context: 'Keep this personal context out of research.',
    imageDataURL: photo,
    history: [{ role: 'assistant', content: 'Prior answer' }],
  }
  const chatResponse = await api.chat(payload)
  assert.equal(chatResponse.status, 200)
  assert.deepEqual(await chatResponse.json(), {
    text: 'Answer',
    sources: [{ url: 'https://example.com/docs', title: 'Docs' }],
    usage: { inputTokens: 10, outputTokens: 3, totalTokens: 13 },
  })
  assert.equal(upstream[0].store, false)
  assert.equal(upstream[0].tools, undefined)
  assert.match(upstream[0].input[1].content, /personal context/i)
  assert.deepEqual(upstream[0].input[2].content[1], { type: 'input_image', image_url: photo, detail: 'low' })

  assert.equal((await api.chat({ ...payload, webSearch: true })).status, 200)
  assert.deepEqual(upstream[1].tools, [{ type: 'web_search', search_context_size: 'low' }])
  assert.equal(upstream[1].input.length, 1)
  assert.deepEqual((await (await api.request('/v1/usage')).json()).used, { chat: 2, webSearch: 1, realtime: 0 })
})

test('validates payloads before committing durable request allowances', async t => {
  let calls = 0
  const setup = await fixture(t, async () => {
    calls += 1
    return Response.json({ output: [{ type: 'message', content: [{ type: 'output_text', text: 'Answer' }] }] })
  }, { limits: { chat: 1, webSearch: 1, realtime: 1 } })
  const api = await connect(t, setup)
  assert.equal((await api.chat({ message: 'Hello', imageDataURL: 'https://example.com/image.png' })).status, 400)
  assert.equal((await api.chat({ message: 'Hello', history: [{ role: 'system', content: 'No' }] })).status, 400)
  assert.equal((await api.chat({ message: 'z'.repeat(2 * 1024 * 1024 + 100) })).status, 413)
  assert.equal((await api.chat({ message: 'Hello' })).status, 200)
  await api.close()

  const restarted = await connect(t, setup)
  assert.equal((await restarted.chat({ message: 'Second turn' })).status, 429)
  assert.equal(calls, 1)
})

test('negotiates one realtime call, returns its identity and hangs up through the server', async t => {
  const visited = []
  const setup = await fixture(t, async (url, options) => {
    visited.push(url)
    if (url.endsWith('/hangup')) return new Response(null, { status: 204 })
    assert.equal(options.body.get('sdp'), offer)
    const session = JSON.parse(options.body.get('session'))
    assert.equal(session.model, 'gpt-realtime-2.1-mini')
    assert.equal(session.audio.input.turn_detection.interrupt_response, true)
    return new Response(answer, { status: 201, headers: { Location: answerLocation } })
  })

  const api = await connect(t, setup)
  const result = await api.startCall()
  assert.equal(result.status, 200)
  assert.equal(result.headers.get('x-jarvis-call-id'), 'rtc_test')
  assert.equal(result.headers.get('x-jarvis-call-max-seconds'), '300')
  assert.equal(await result.text(), answer)
  assert.equal(JSON.parse(await readFile(setup.config.statePath, 'utf8')).call, 'rtc_test')
  assert.equal((await api.startCall()).status, 409)

  assert.equal((await api.request('/v1/realtime/call/rtc_test', { method: 'DELETE' })).status, 204)
  assert.equal((await api.request('/v1/realtime/call/rtc_test', { method: 'DELETE' })).status, 204)
  assert.deepEqual(visited, [
    'https://api.openai.com/v1/realtime/calls',
    'https://api.openai.com/v1/realtime/calls/rtc_test/hangup',
  ])
  assert.equal(JSON.parse(await readFile(setup.config.statePath, 'utf8')).call, undefined)
})

test('ends a voice call recorded before a server restart', async t => {
  let hangupURL
  const setup = await fixture(t, async url => {
    hangupURL = url
    return new Response(null, { status: 404 })
  })
  await writeFile(setup.config.statePath, JSON.stringify({
    date: '2026-11-28', used: { chat: 1, webSearch: 0, realtime: 1 }, call: 'rtc_previous',
  }))
  const api = await connect(t, setup)
  assert.equal((await api.request('/v1/realtime/call/rtc_previous', { method: 'DELETE' })).status, 204)
  assert.equal(hangupURL, 'https://api.openai.com/v1/realtime/calls/rtc_previous/hangup')
  assert.equal(JSON.parse(await readFile(setup.config.statePath, 'utf8')).call, undefined)
})
