// Run with node --test server/tests/camera.test.cjs. No browser, server or camera required.
const assert = require('node:assert/strict')
const {readFileSync} = require('node:fs')
const {join} = require('node:path')
const {test} = require('node:test')
const vm = require('node:vm')

const prompts = require('../prompts.json')
const page = readFileSync(join(__dirname, '../phone/index.html'), 'utf8')
const script = readFileSync(join(__dirname, '../phone/camera.js'), 'utf8')
const flush = () => new Promise(resolve => setImmediate(resolve))

// Keep the remote slots alive across page reloads. Each test gets a fresh server.
function mockMac() {
  const mac = {saved: new Set(), uploads: [], running: false, message: '', result: null}
  mac.corrections = []
  mac.previews = []
  mac.fetch = async (url, {method, headers, body, signal}) => {
    assert.equal(headers.Authorization, 'Bearer test-token')
    let data = {}
    switch (url) {
      case '/health':
        data = {mock: false}
        break
      case '/v1/calibration':
        if (mac.offline) throw Error('Status unavailable')
        data = {
          prompts, saved: [...mac.saved].sort((a, b) => a - b),
          running: mac.running, message: mac.message, result: mac.result
        }
        break
      case '/v1/calibrate': {
        if (mac.reject) throw Error('Upload failed')
        const index = Number(body.get('index'))
        assert.equal(method, 'POST')
        assert.equal(body.get('phrase'), prompts[index])
        assert.equal(body.get('audio'), null)
        mac.uploads.push({index, bytes: body.get('frames').size})
        mac.saved.add(index)
        break
      }
      case '/v1/train':
        assert.equal(method, 'POST')
        assert.equal(mac.saved.size, 24)
        mac.running = true
        mac.message = 'Training'
        break
      case '/v1/preview':
        mac.previews.push({method, body, signal})
        data = {text: mac.previewText ?? 'See you'}
        if (mac.pendingPreview) await mac.pendingPreview
        if (mac.previewError) throw Error('Preview unavailable')
        break
      case '/v1/decode':
        if (mac.decodeError) throw Error('No face')
        mac.lastClip = body.get('frames')
        data = mac.prediction || {text: 'See you soon', alternatives: ['See you later']}
        break
      case '/v1/correct':
        assert.equal(method, 'POST')
        if (mac.reject) throw Error('Could not save')
        mac.corrections.push(body)
        data = {saved: true, training: mac.training || 'saved'}
        break
      default:
        assert.fail('Unexpected request ' + url)
    }
    return {ok: true, status: 200, json: async () => data}
  }
  return mac
}

function element() {
  let shade = 0
  return {
    value: '', disabled: false, textContent: '', classList: {add() {}, remove() {}, toggle(key,value) {this[key] = value}},
    setAttribute(key, value) {this[key] = String(value)},
    setSelectionRange(a,b) {this.selection = this.value.slice(a,b)},
    focus() {}, setPointerCapture() {}, replaceChildren(...items) { this.children = items },
    append(...items) { this.children.push(...items) }, children: [],
    getContext: () => ({
      drawImage() {}, setTransform() {}, scale() {}, rotate() {},
      getImageData: () => ({data: new Uint8Array(88 * 88 * 4).fill(++shade)})
    })
  }
}

async function start(mac, {videoCallbacks = true} = {}) {
  const el = {}
  for (const [tag, id] of page.matchAll(/<[^<>]*? id="([^"]+)"[^<>]*?>/g)) {
    el[id] = {...element(), hidden: tag.includes('hidden')}
  }
  Object.defineProperty(el.text, 'textContent', {
    get() {return this.children.map(item=>item.textContent ?? item).join('')},
    set(value) {this.children = [value]}
  })
  el.token.value = 'test-token'
  const events = {}, timers = new Map()
  const addEventListener = (name, fn) => { events[name] = fn }
  const document = {
    getElementById: id => el[id], createElement: element, body: element(),
    elementFromPoint: () => el.hold, addEventListener
  }
  const track = {stopped: false, stop() { this.stopped = true }}
  const navigator = {clipboard: {writeText: async text => { el.copied = text }}, mediaDevices: {getUserMedia: async options => {
    assert.equal(options.audio, false)
    track.stopped = false
    return {getTracks: () => [track]}
  }}}
  let seq = 0, clock = 0, nextFrame, moving
  const schedule = fn => { nextFrame = fn; return ++seq }
  const unschedule = () => { nextFrame = null }
  Object.assign(el.video, {videoWidth: 640, videoHeight: 480, clientWidth: 340, clientHeight: 300, currentTime: 0, play: async () => {}})
  if (videoCallbacks) {
    el.video.requestVideoFrameCallback = schedule
    el.video.cancelVideoFrameCallback = unschedule
  }
  // Synthetic feature positions exercise the real cropper and motion checks.
  const face = Array.from({length: 478}, () => ({x: 0.5, y: 0.5}))
  face[33].x = face[133].x = 0.35
  face[362].x = face[263].x = 0.65
  face[61].x = 0.4
  face[291].x = 0.6
  const landmarks = {detectForVideo() {
    const gap = moving ? 0.02 + 0.018 * Math.cos(clock / 100) : 0.01
    face[13].y = 0.5 - gap
    face[14].y = 0.5 + gap
    return {faceLandmarks: mac.noFace ? [] : [face]}
  }}
  const context = vm.createContext({
    window: {addEventListener}, document, navigator, fetch: (...args) => mac.fetch(...args), landmarks,
    Blob, FormData, AbortController, performance: {now: () => clock},
    requestAnimationFrame: schedule, cancelAnimationFrame: unschedule,
    setTimeout(fn, ms) { timers.set(++seq, {fn, ms}); return seq },
    clearTimeout(id) { timers.delete(id) }
  })
  vm.runInContext(script, context, {filename: 'camera.js'})
  vm.runInContext('detector = landmarks', context) // Avoid importing MediaPipe.

  const pointer = {isPrimary: true, pointerId: 1, preventDefault() {}}
  async function calibrate() {
    await el.login.onsubmit(pointer)
    assert.equal(el.mode.hidden, false, el.status.textContent)
    await el.mode.onclick()
    assert.equal(el.practice.hidden, false, el.status.textContent)
  }
  function press(motion = true) {
    assert.equal(el.hold.hidden, false)
    assert.equal(el.hold.disabled, false)
    moving = motion
    el.hold.onpointerdown(pointer)
  }
  function advance(frames) {
    // Keep currentTime fixed for video callbacks to exercise metadata.mediaTime.
    for (let i = 0; i < frames && nextFrame; i++) {
      clock += 40
      if (videoCallbacks) nextFrame(clock, {mediaTime: clock / 1000})
      else {
        el.video.currentTime = clock / 1000
        nextFrame(clock)
      }
    }
  }
  async function release(kind = 'up') {
    if (kind === 'hide') {
      document.hidden = true
      events.visibilitychange()
      document.hidden = false
    } else {
      el.hold['onpointer' + kind](pointer)
    }
    await flush()
  }
  async function record({frames = 40, motion = true, release: kind = 'up'} = {}) {
    press(motion)
    advance(videoCallbacks ? frames : frames-1) // Fallback samples on press.
    await release(kind)
  }
  async function poll() {
    const timer = [...timers].find(([, task]) => task.ms < 10000)
    assert.ok(timer, 'Expected a pending progress check')
    timers.delete(timer[0])
    await timer[1].fn()
    await flush()
  }
  await calibrate()
  function idlePreview() {
    clock += 100
    nextFrame(clock,{mediaTime:clock/1000})
  }
  return {el, record, calibrate, track, poll, idlePreview, press, advance, release}
}

test('24 recordings advance through three lighting groups and enable training', async () => {
  const mac = mockMac()
  const {el, record, track, poll} = await start(mac)
  for (let i = 0; i < 24; i++) {
    assert.equal(el.progress.value, i)
    assert.equal(el.phrase.textContent, prompts[i])
    assert.match(el.number.textContent, new RegExp('Light ' + (1 + Math.floor(i / 8))))
    assert.equal(el.train.hidden, true)
    await record()
    assert.deepEqual(mac.uploads[i], {index: i, bytes: 40 * 88 * 88})
  }
  assert.equal(el.progress.value, 24)
  assert.equal(mac.previews.length, 0)
  assert.equal(el.train.hidden, false)
  await el.train.onclick()
  assert.ok(track.stopped)
  assert.equal(el.train.hidden, true)
  assert.equal(el.phrase.textContent, 'Training')
  mac.running = false
  mac.message = 'New personal model active'
  mac.result = {words: 50, stock: 11, candidate: 5, active: 5}
  await poll()
  assert.equal(el.phrase.textContent, mac.message)
  assert.match(el.lighting.textContent, /Stock 11 .*New 5 .*Active 5/)
  assert.ok(el.retake.hidden && el.retakeChoice.hidden)
})

test('short, motionless, canceled or interrupted holds never upload', async () => {
  const mac = mockMac()
  const {el, record, calibrate, track} = await start(mac, {videoCallbacks: false})
  await record({frames: 10})
  await record({motion: false})
  assert.match(el.status.textContent, /lip movement/i)
  await record({release: 'cancel'})
  await record({release: 'hide'})
  assert.ok(track.stopped)
  assert.equal(mac.uploads.length, 0)
  await calibrate()
  assert.equal(el.phrase.textContent, prompts[0])
  await record()
  assert.equal(mac.saved.size, 1)
})

test('failed uploads retry the same slot, reload resumes, retakes replace slots', async () => {
  const mac = mockMac()
  const first = await start(mac)
  mac.reject = true
  await first.record()
  assert.equal(first.el.phrase.textContent, prompts[0])
  assert.equal(mac.saved.size, 0)
  mac.reject = false
  await first.record()
  await first.record()
  const {el, record} = await start(mac)
  assert.equal(el.phrase.textContent, prompts[2])
  el.retake.onclick()
  assert.equal(el.phrase.textContent, prompts[1])
  await record()
  el.retakeChoice.value = '0'
  el.retakeChoice.onchange({target: el.retakeChoice})
  assert.equal(el.phrase.textContent, prompts[0])
  await record()
  assert.deepEqual(mac.uploads.map(item => item.index), [0, 1, 1, 0])
  assert.equal(el.phrase.textContent, prompts[2])
  await el.mode.onclick()
  await record()
  assert.equal(el.text.textContent, 'See you soon')
})

test('retrying status after an upload cannot duplicate the saved recording', async () => {
  const mac = mockMac()
  const {el, record, poll} = await start(mac)
  mac.offline = true
  await record()
  assert.equal(el.hold.hidden, true)
  assert.match(el.status.textContent, /retry/i)
  mac.offline = false
  await poll()
  assert.equal(el.hold.hidden, false)
  assert.equal(el.phrase.textContent, prompts[1])
  assert.equal(mac.uploads.length, 1)
})

test('an outdated status response cannot reopen practice after Done', async () => {
  const mac = mockMac()
  const {el, record} = await start(mac)
  await el.mode.onclick()
  const fetch = mac.fetch
  let complete
  const pending = new Promise(resolve => { complete = resolve })
  mac.corrections = []
  mac.fetch = async (url, options) => {
    if (url === '/v1/calibration') await pending
    return fetch(url, options)
  }
  const refresh = el.mode.onclick()
  await el.mode.onclick()
  complete()
  await refresh
  assert.equal(el.practice.hidden, true)
  await record()
  assert.equal(el.text.textContent, 'See you soon')
  assert.equal(mac.uploads.length, 0)
})

test('reopening during training recovers from a lost poll and shows the stock decision', async () => {
  const mac = mockMac()
  mac.saved = new Set(prompts.keys())
  mac.running = true
  const {el, poll} = await start(mac)
  assert.ok(el.train.hidden && el.retake.hidden && el.retakeChoice.hidden)
  mac.offline = true
  await poll()
  assert.match(el.status.textContent, /retry/i)
  mac.offline = mac.running = false
  mac.message = 'Stock model retained'
  mac.result = {words: 40, stock: 7, candidate: 8, active: 7}
  await poll()
  assert.equal(el.phrase.textContent, mac.message)
  assert.match(el.lighting.textContent, /Stock 7 .*New 8 .*Active 7/)
  assert.equal(el.train.hidden, true)
})

test('a selected alternate seeds the draft, and only Save & learn sends the clip', async () => {
  const mac = mockMac()
  const {el, record} = await start(mac)
  await el.mode.onclick()
  await record()
  assert.equal(el.correct.hidden, false)
  el.choices.children[0].onclick()
  el.correct.onclick()
  assert.equal(el.phraseEdit.value, 'See you later')
  el.phraseEdit.value = 'discard me'
  el.cancelEdit.onclick()
  assert.equal(el.text.textContent, 'See you later')
  assert.equal(el.editor.hidden, true)
  assert.equal(mac.corrections.length, 0)
  el.correct.onclick()
  await el.saveEdit.onclick()
  assert.equal(mac.corrections.length, 1)
  const form = mac.corrections[0]
  assert.equal(form.get('phrase'), 'See you later')
  assert.equal(form.get('original'), 'See you soon')
  assert.deepEqual([...form.keys()].sort(), ['frames', 'original', 'phrase'])
  assert.deepEqual(await form.get('frames').arrayBuffer(), await mac.lastClip.arrayBuffer())
  assert.equal(el.correct.hidden, true)
  assert.equal(el.editor.hidden, true)
  assert.equal(el.choices.children.length, 0)
  assert.equal(el.status.textContent, 'Saved on your Mac.')
})

test('editing a personalized result preserves the original prediction and updates Copy', async () => {
  const mac = mockMac()
  mac.prediction = {text: 'Blue', original: 'Blew', alternatives: []}
  mac.training = 'started'
  const {el, record} = await start(mac)
  await el.mode.onclick()
  await record()
  el.correct.onclick()
  assert.equal(el.phraseEdit.value, 'Blue')
  el.phraseEdit.value = '   '
  await el.saveEdit.onclick()
  assert.equal(mac.corrections.length, 0)
  el.phraseEdit.value = '  Blue\nmoon  '
  mac.reject = true
  await el.saveEdit.onclick()
  assert.equal(el.editor.hidden, false)
  assert.equal(el.saveEdit.disabled, false)
  assert.match(el.editNote.textContent, /Could not save/)
  mac.reject = false
  await Promise.all([el.saveEdit.onclick(), el.saveEdit.onclick()])
  assert.equal(mac.corrections.length, 1)
  assert.equal(mac.corrections[0].get('original'), 'Blew')
  assert.equal(mac.corrections[0].get('phrase'), 'Blue moon')
  assert.equal(el.text.textContent, 'Blue moon')
  assert.match(el.status.textContent, /Training/)
  await el.copy.onclick()
  assert.equal(el.copied, 'Blue moon')
})

test('starting another recording or calibration invalidates the previous clip', async () => {
  const mac = mockMac()
  const {el, record} = await start(mac)
  await el.mode.onclick()
  await record()
  mac.decodeError = true
  await record()
  assert.equal(el.correct.hidden, true)
  assert.equal(el.result.hidden, true)
  mac.decodeError = false
  await record()
  await el.mode.onclick()
  await record()
  await el.mode.onclick()
  el.correct.onclick()
  assert.equal(el.editor.hidden, true)
  assert.equal(mac.corrections.length, 0)
  mac.training = 'queued'
  await record({frames: 31})
  el.correct.onclick()
  await el.saveEdit.onclick()
  assert.equal(mac.corrections[0].get('frames').size, 31 * 88 * 88)
  assert.equal(mac.corrections[0].get('phrase'), 'See you soon')
  assert.match(el.status.textContent, /Queued/)
})

test('stopping during a save prevents a late response from overwriting a new result', async () => {
  const mac = mockMac()
  const {el, record, calibrate} = await start(mac)
  const fetch = mac.fetch
  let finish
  const pending = new Promise(resolve => { finish = resolve })
  mac.fetch = async (url, options) => {
    if (url === '/v1/correct') await pending
    return fetch(url, options)
  }
  await el.mode.onclick()
  await record()
  el.correct.onclick()
  el.phraseEdit.value = 'Old message'
  const saving = el.saveEdit.onclick()
  el.stop.onclick()
  assert.equal(el.phraseEdit.value, '')
  assert.equal(el.editor.hidden, true)
  await calibrate()
  await el.mode.onclick()
  await record()
  finish()
  await saving
  assert.equal(el.text.textContent, 'See you soon')
  assert.equal(el.correct.hidden, false)
})

test('live tracking clears when face disappears, never uploads idle frames', async () => {
  const mac = mockMac()
  const {el, idlePreview} = await start(mac)
  idlePreview()
  assert.equal(el.trackingState.textContent, 'Lips tracked')
  assert.equal(el.tracking.classList.visible, true)
  assert.equal(el.tracking.viewBox, '0 0 640 480')
  assert.equal(el.cornerL.cx, '256')
  assert.match(el.outline.d, /^M.*Q.*Z$/)
  mac.noFace = true
  idlePreview()
  assert.equal(el.tracking.classList.visible, false)
  assert.equal(el.trackingState.textContent, 'Center your lips')
  el.stop.onclick()
  assert.equal(el.trackingState.hidden, true)
  assert.equal(mac.uploads.length + mac.corrections.length + mac.previews.length, 0)
  assert.equal(mac.lastClip, undefined)
})

test('tap one word to replace it and preserve punctuation and the original clip', async () => {
  const mac = mockMac()
  mac.prediction = {text: 'My name is Martin Smith.', alternatives: []}
  const {el, record} = await start(mac)
  await el.mode.onclick()
  await record()
  el.text.children.find(item=>item.textContent==='Martin').onclick()
  assert.equal(el.phraseEdit.selection, 'Martin')
  el.phraseEdit.value = el.phraseEdit.value.replace('Martin','Parker')
  await el.saveEdit.onclick()
  assert.equal(mac.corrections[0].get('phrase'), 'My name is Parker Smith.')
  assert.equal(mac.corrections[0].get('original'), mac.prediction.text)
})

test('live draft replaces text at half-second intervals and sends only the last 100 frames', async () => {
  const mac = mockMac()
  const {el, press, advance, release} = await start(mac)
  await el.mode.onclick()
  press()
  advance(16)
  assert.equal(mac.previews.length, 0)
  advance(1)
  await flush()
  assert.equal(mac.previews.length, 1)
  assert.equal(mac.previews[0].method, 'POST')
  assert.deepEqual([...mac.previews[0].body.keys()], ['frames'])
  assert.equal(mac.previews[0].body.get('frames').size, 17 * 88 * 88)
  assert.equal(el.draftText.textContent, 'See you')
  assert.equal(el.liveDraft.hidden, false)
  assert.equal(el.result.hidden, true)
  advance(12)
  assert.equal(mac.previews.length, 1)
  mac.previewText = 'I see you'
  advance(1)
  await flush()
  assert.equal(mac.previews.length, 2)
  assert.equal(el.draftText.textContent, 'I see you')
  for (let i=0; i<6; i++) {
    advance(13)
    await flush()
  }
  await release()
  const last = mac.previews.at(-1).body.get('frames')
  assert.equal(mac.lastClip.size, 108 * 88 * 88)
  assert.deepEqual(await last.arrayBuffer(), await mac.lastClip.slice(-100 * 88 * 88).arrayBuffer())
  assert.equal(el.liveDraft.hidden, true)
  assert.equal(el.draftText.textContent, '')
  assert.equal(el.text.textContent, 'See you soon')
  assert.equal(mac.corrections.length, 0)
})

test('slow drafts never queue and release submits immediately even when abort is ignored', async () => {
  const mac = mockMac()
  const {el, press, advance, release} = await start(mac)
  await el.mode.onclick()
  let finish
  mac.pendingPreview = new Promise(resolve => {finish = resolve})
  press()
  advance(20)
  await flush()
  advance(40)
  await flush()
  assert.equal(mac.previews.length, 1)
  await release()
  assert.equal(mac.previews[0].signal.aborted, true)
  assert.equal(el.text.textContent, 'See you soon')
  finish()
  await flush()
  assert.equal(el.liveDraft.hidden, true)
  assert.equal(el.draftText.textContent, '')
  assert.equal(el.text.textContent, 'See you soon')
})

test('cancel clears drafts and an old response cannot enter a new recording', async () => {
  const mac = mockMac()
  const {el, press, advance, release} = await start(mac)
  await el.mode.onclick()
  press()
  advance(17)
  await flush()
  assert.equal(el.liveDraft.hidden, false)
  let finish
  mac.pendingPreview = new Promise(resolve => {finish = resolve})
  advance(13)
  await release('cancel')
  assert.equal(el.draftText.textContent, '')
  assert.equal(mac.previews.at(-1).signal.aborted, true)
  assert.equal(mac.lastClip, undefined)
  mac.pendingPreview = null
  mac.previewText = 'New phrase'
  press()
  advance(17)
  await flush()
  finish()
  await flush()
  assert.equal(el.draftText.textContent, 'New phrase')
  await release('hide')
  assert.equal(el.liveDraft.hidden, true)
  assert.equal(el.draftText.textContent, '')
  assert.equal(mac.lastClip, undefined)
})

test('preview failures leave final decoding available with the animation fallback', async () => {
  const mac = mockMac()
  mac.previewError = true
  const {el, press, advance, release} = await start(mac, {videoCallbacks: false})
  await el.mode.onclick()
  press()
  advance(20)
  await flush()
  assert.equal(mac.previews.length, 1)
  assert.equal(el.liveDraft.hidden, true)
  assert.match(el.status.textContent, /Recording/)
  await release()
  assert.equal(el.text.textContent, 'See you soon')
  assert.equal(el.correct.hidden, false)
})
