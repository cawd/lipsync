const $ = id => document.getElementById(id)
const video = $('video'), hold = $('hold'), status = $('status')
const canvas = document.createElement('canvas')
canvas.width = canvas.height = 88
const ctx = canvas.getContext('2d', {willReadFrequently:true})
let detector, stream, timer, active, idle, generation = 0, decoding = false

let practice = null, poll, lastSaved, refreshNumber = 0
const lights = [
  'Face a window or soft light.',
  'Change rooms or turn toward side lighting.',
  'Try softer light with your lips still clearly visible.'
]
function leavePractice() {
  clearTimeout(poll)
  practice = null
  refreshNumber++
  $('retakeChoice').hidden = true
  lastSaved = undefined
  document.body.classList.remove('calibrating')
  $('practice').hidden = true
  $('mode').textContent = 'Calibrate'
  hold.hidden = !stream
  hold.textContent = 'Hold to mouth'
  status.textContent = stream ? 'Ready to read your lips.' : 'Camera off'
}
function renderPractice() {
  const {prompts, saved, running, result, message, index} = practice
  const done = index < 0
  document.body.classList.add('calibrating')
  $('mode').textContent = 'Done'
  $('practice').hidden = false
  $('progress').value = saved.length
  $('number').textContent = done ? '24 clips saved' : 'Phrase ' + (index+1) + ' of 24 · Light ' + (Math.floor(index/8)+1) + ' of 3'
  $('retake').hidden = !stream || running || lastSaved === undefined || index === lastSaved
  const chooser = $('retakeChoice')
  chooser.hidden = !stream || running || saved.length < 2
  if (!chooser.hidden) {
    chooser.replaceChildren(...[-1,...saved].map(i => {
      const option = document.createElement('option')
      option.value = String(i)
      option.textContent = i < 0 ? 'Retake a saved phrase…' : (i+1) + '. ' + prompts[i]
      return option
    }))
    chooser.value = '-1'
  }
  hold.hidden = done || running || !stream
  hold.textContent = 'Hold to record'
  $('train').hidden = !done || running || !!result
  if (!done) {
    $('phrase').textContent = prompts[index]
    $('lighting').textContent = lights[Math.floor(index/8)]
    status.textContent = 'Hold through the last word. Release to save mouth crops on your Mac.'
    return
  }
  $('phrase').textContent = message || 'Ready to train'
  $('lighting').textContent = '18 clips for training, 6 for checking the result. Only a better model is kept.'
  status.textContent = running ? 'You can leave this page. Your Mac will keep working.' : ''
  if (result) {
    $('lighting').textContent = 'Word errors across ' + result.words + ' held-out words · Stock ' +
        result.stock + ' · New ' + result.candidate + ' · Active ' + result.active
    status.textContent = 'Lower is better. Tap Done to try another message.'
  }
}
async function refreshPractice(id) {
  clearTimeout(poll)
  const n = ++refreshNumber
  let data
  try { data = await request('/v1/calibration') }
  catch (error) {
    if (id !== generation || !practice || n !== refreshNumber) return
    if (error.message === 'Check your server token.') { stop(); status.textContent = error.message; return }
    hold.hidden = $('train').hidden = $('retake').hidden = $('retakeChoice').hidden = true
    status.textContent = 'Checking saved progress… Retrying in 2 seconds.'
    poll = setTimeout(()=>refreshPractice(id),2000)
    return
  }
  if (id !== generation || !practice || n !== refreshNumber) return
  const index = data.prompts.findIndex((_,i)=>!data.saved.includes(i))
  practice = {...data,index}
  if (lastSaved === undefined && data.saved.length) lastSaved = data.saved.at(-1)
  renderPractice()
  if (data.running) poll = setTimeout(()=>refreshPractice(id),2000)
}
$('retakeChoice').onchange = event => {
  const index = Number(event.target.value)
  if (!stream || active || decoding || practice?.running || !practice?.saved?.includes(index)) return
  practice.index = index
  renderPractice()
}
$('mode').onclick = async () => {
  if (active || decoding || !$('editor').hidden) return
  if (practice) { if (stream) leavePractice(); else stop(); return }
  const id = generation
  clearResult()
  practice = {}
  hold.hidden = true
  try { await refreshPractice(id) }
  catch(error) { leavePractice(); status.textContent=error.message }
}
$('retake').onclick = () => {
  if (!stream || active || decoding || practice?.running || lastSaved === undefined) return
  practice.index = lastSaved
  renderPractice()
}
$('train').onclick = async () => {
  if (decoding || !practice || practice.running) return
  const id = generation
  $('train').disabled = $('retake').disabled = $('retakeChoice').disabled = true
  try {
    await request('/v1/train',new FormData())
    if (id !== generation || !practice) return
    stream?.getTracks().forEach(t=>t.stop())
    stream = video.srcObject = null
    cancelFrame()
    drawTracking(null)
    clearTimeout(idle)
    $('finder').hidden = $('stop').hidden = true
    await refreshPractice(id)
  } catch(error) { status.textContent = error.message }
  finally { $('train').disabled = $('retake').disabled = $('retakeChoice').disabled = false }
}
async function request(path, form, signal) {
  const reply = await fetch(path, {
    method: form ? 'POST' : 'GET', body:form, signal,
    headers:{Authorization: 'Bearer ' + $('token').value.trim()}, cache:'no-store'
  })
  if (path === '/v1/correct' && reply.status === 404) throw Error('Update the Mac server to enable corrections.')
  if (reply.status === 401) throw Error('Check your server token.')
  const data = await reply.json().catch(() => ({}))
  if (!reply.ok) throw Error(typeof data.detail === 'string' ? data.detail : 'Check the server on your Mac.')
  if (data.mock) throw Error('Load the visual model on your Mac.')
  return data
}
async function loadDetector() {
  const {FilesetResolver, FaceLandmarker} = await import('/vision.mjs')
  return FaceLandmarker.createFromOptions(await FilesetResolver.forVisionTasks('/wasm'), {
    baseOptions:{modelAssetPath:'/face.task'}, runningMode:'VIDEO', numFaces:1
  })
}
function resetIdle() {
  clearTimeout(idle)
  idle = setTimeout(stop, 180000)
}
function stop() {
  generation++
  clearTimeout(idle)
  cancelFrame()
  clearDraft()
  active = null
  decoding = false
  stream?.getTracks().forEach(t=>t.stop())
  stream = null
  drawTracking(null)
  video.srcObject = null
  clearResult()
  leavePractice()
  $('mode').hidden = true
  $('finder').hidden = false
  $('login').hidden = $('start').disabled = false
  hold.hidden = $('stop').hidden = true
  hold.disabled = false
  hold.classList.remove('busy')
  hold.textContent = 'Hold to mouth'
  status.textContent = 'Camera off'
}
$('login').onsubmit = async event => {
  event.preventDefault()
  const id = ++generation
  $('start').disabled = true
  status.textContent = 'Connecting to your Mac…'
  try {
    if (!navigator.mediaDevices?.getUserMedia) throw Error('Open this HTTPS link directly in Safari to use the camera.')
    await request('/health')
    if (id !== generation) return
    status.textContent = 'Loading face tracking…'
    detector ??= await loadDetector()
    if (id !== generation) return
    const camera = await navigator.mediaDevices.getUserMedia({
      video:{facingMode:'user', width:{ideal:640},height:{ideal:480},frameRate:{ideal:30}},audio:false
    })
    if (id !== generation) { camera.getTracks().forEach(t=>t.stop()); return }
    stream = video.srcObject = camera
    await video.play()
    if (id !== generation) return
    lastPreview = -Infinity
    preview()
    $('login').hidden = true
    $('mode').hidden = false
    hold.hidden = $('stop').hidden = false
    status.textContent = 'Face the camera. Hold the bar, mouth a short phrase, then release.'
    resetIdle()
  } catch (error) {
    if (id !== generation) return
    stop()
    status.textContent = error.message
  }
}
// Mirror the same aspect-fill geometry as the video. Only the detached 88x88
// canvas feeds the decoder. Idle tracking never exports or stores any crops.
const overlay = $('tracking'), trackingState = $('trackingState')
const outer = [61,185,40,39,37,0,267,269,270,409,291,375,321,405,314,17,84,181,91,146]
const inner = [78,191,80,81,82,13,312,311,310,415,308,324,318,402,317,14,87,178,88,95]
const marks = [[61,'cornerL'],[291,'cornerR'],[0,'upper'],[17,'lower']]
let lastPreview = -Infinity, lastDetection = -1

function drawTracking(face) {
  const w = video.videoWidth, h = video.videoHeight
  const scale = Math.max(video.clientWidth / w, video.clientHeight / h)
  // A portrait feed may extend beyond the shorter calibration viewport.
  const visible = face && marks.every(([i]) =>
    Math.abs(face[i].x - .5)*w*scale < video.clientWidth/2 &&
    Math.abs(face[i].y - .5)*h*scale < video.clientHeight/2)
  trackingState.hidden = !stream
  trackingState.textContent = !stream ? '' : !visible ? 'Center your lips' : active ? 'Recording' : 'Lips tracked'
  overlay.classList.toggle('visible', !!visible)
  overlay.classList.toggle('recording', !!visible && !!active)
  if (!visible) return
  overlay.setAttribute('viewBox', '0 0 ' + w + ' ' + h)
  function contour(ids) {
    const coords = ids.map(i=>[face[i].x*w, face[i].y*h])
    const mid = ([a,b],[x,y])=>[(a+x)/2,(b+y)/2]
    let d = 'M' + mid(coords.at(-1),coords[0])
    for (let i=0; i<coords.length; i++) {
      d += 'Q' + coords[i] + ' ' + mid(coords[i],coords[(i+1)%coords.length])
    }
    return d + 'Z'
  }
  $('outline').setAttribute('d',contour(outer))
  $('opening').setAttribute('d',contour(inner))
  for (const [index,id] of marks) {
    $(id).setAttribute('cx',face[index].x*w)
    $(id).setAttribute('cy',face[index].y*h)
    $(id).setAttribute('r',(index===61 || index===291 ? 2.2 : 1.6)/scale)
  }
}
function detect(time) {
  // Safari can invoke a button handler and a video callback within one tick.
  lastDetection = Math.max(lastDetection+1,Math.floor(time))
  return detector.detectForVideo(video,lastDetection).faceLandmarks[0]
}
function preview() {
  if (!stream || active) return
  const now = performance.now()
  if (now-lastPreview >= 70 && $('editor').hidden) {
    lastPreview = now
    try { drawTracking(detect(now)) }
    catch { drawTracking(null) }
  }
  nextFrame()
}

function crop(time) {
  const face = detect(time)
  if (!face) { drawTracking(null); return }
  const w = video.videoWidth, h = video.videoHeight
  function mean(indices, axis, scale) {
    return indices.reduce((sum,i)=>sum+face[i][axis],0) * scale / indices.length
  }
  const eyes = [[33,133],[362,263]]
  // Smooth roll and scale without smoothing the mouth movements themselves.
  const delta = axis => mean(eyes[1],axis,axis==='x'?w:h) - mean(eyes[0],axis,axis==='x'?w:h)
  const latestX = delta('x'), latestY = delta('y')
  const dx = active.dx = 0.6 * latestX + 0.4 * (active.dx ?? latestX)
  const dy = active.dy = 0.6 * latestY + 0.4 * (active.dy ?? latestY)
  const distance = Math.hypot(dx,dy)
  const lips = [61,291,0,17,13,14]
  const x = mean(lips,'x',w), y = mean(lips,'y',h)
  if (distance < 32 || Math.min(x,w-x,y,h-y) < 44*(Math.abs(dx)+Math.abs(dy))/54.3) { drawTracking(null); return }
  drawTracking(face)
  const span = (a,b) => Math.hypot((face[a].x-face[b].x)*w,(face[a].y-face[b].y)*h)
  const width = span(61,291)
  if (width > 0) active.openings.push(span(13,14)/width)
  ctx.setTransform(1,0,0,1,44,44)
  ctx.scale(54.3/distance,54.3/distance)
  ctx.rotate(-Math.atan2(dy,dx))
  ctx.drawImage(video,-x,-y)
  const rgba = ctx.getImageData(0,0,88,88).data
  const gray = new Uint8Array(88*88)
  for (let i=0,j=0;i<gray.length;i++,j+=4) gray[i] = (77*rgba[j]+150*rgba[j+1]+29*rgba[j+2])>>8
  return gray
}
function cancelFrame() {
  if (video.cancelVideoFrameCallback) video.cancelVideoFrameCallback(timer)
  else cancelAnimationFrame(timer)
}
function nextFrame() {
  const tick = active ? sample : preview
  timer = video.requestVideoFrameCallback ? video.requestVideoFrameCallback(tick) : requestAnimationFrame(tick)
}
// Preview only the recent four seconds. Never queue a stale window behind
// a slow request, and keep the full recording intact for the final decode.
async function updateDraft(take, now) {
  if (take.frames.length < 17 || take.pending || now < take.nextDraft) return
  take.nextDraft = now + 500
  take.pending = new AbortController()
  const form = new FormData()
  form.append('frames', new Blob(take.frames.slice(-100)), 'frames.gray')
  try {
    const data = await request('/v1/preview', form, take.pending.signal)
    if (active !== take || !data.text?.trim()) return
    const line = $('draftText')
    line.textContent = data.text.trim()
    $('liveDraft').hidden = false
    line.scrollTop = line.scrollHeight
  } catch {
    // Older or busy servers can still decode the complete phrase on release.
  } finally {
    take.pending = null
  }
}
function clearDraft() {
  active?.pending?.abort()
  $('liveDraft').hidden = true
  $('draftText').textContent = ''
}
function sample(_, metadata) {
  if (!active) return
  const now = performance.now()
  const timestamp = metadata?.mediaTime ?? video.currentTime
  active.start ??= timestamp
  const slot = Math.round((timestamp-active.start)*25)
  if (slot >= 375) { finish(); return }
  if (slot > active.slot && timestamp !== active.last) {
    active.slot = slot
    active.last = timestamp
    let frame
    try { frame = crop(now) }
    catch (error) { cancel(error.message); return }
    if (frame) {
      const frames = active.frames
      if (slot-frames.length > 6) { cancel('Tracking lost. Keep your face centered and try again.'); return }
      while (frames.length < slot) frames.push(frames.at(-1) ?? frame)
      frames.push(frame)
      active.valid++
      if (!practice) updateDraft(active, now)
    }
    status.textContent = frame ? 'Recording · ' + ((slot+1)/25).toFixed(1) + ' s' : 'Move your face into view'
  }
  nextFrame()
}
function cancel(message) {
  clearDraft()
  active = null
  cancelFrame()
  lastPreview = -Infinity
  if (stream) nextFrame()
  hold.textContent = practice ? 'Hold to record' : 'Hold to mouth'
  hold.classList.remove('busy')
  status.textContent = message
}
hold.onpointerdown = event => {
  if (!stream || decoding || active || !event.isPrimary || !$('editor').hidden) return
  if (!practice) clearResult()
  event.preventDefault()
  hold.setPointerCapture(event.pointerId)
  resetIdle()
  cancelFrame()
  active = {pointer:event.pointerId,slot:-1,last:-1,valid:0,frames:[],openings:[],nextDraft:0}
  hold.textContent = practice ? 'Release to save' : 'Release to decode'
  hold.classList.add('busy')
  if (video.requestVideoFrameCallback) nextFrame()
  else sample()
}
hold.oncontextmenu = event => event.preventDefault()
hold.onpointerup = event => {
  if (event.pointerId !== active?.pointer) return
  if (document.elementFromPoint(event.clientX,event.clientY) === hold) finish()
  else cancel('Canceled')
}
hold.onlostpointercapture = hold.onpointercancel = event => {
  if (event.pointerId === active?.pointer) cancel('Canceled')
}
async function finish() {
  const {frames,valid,slot,openings} = active
  cancel(practice ? 'Saving on your Mac…' : 'Reading lips…')
  if (practice && frames.length < 25) { status.textContent = 'Too short. Hold for the whole phrase and try again.'; return }
  if (valid < 5 || valid*2 < frames.length || slot-frames.length >= 5) {
    status.textContent = 'Keep your face centered and hold a little longer.'
    return
  }
  if (practice && openings.length > 0) {
    const mean = openings.reduce((a,b)=>a+b,0) / openings.length
    const variation = Math.sqrt(openings.reduce((a,b)=>a+(b-mean)**2,0)/openings.length)
    if (variation < 0.009) { status.textContent = 'Very little lip movement detected. Try the whole phrase again.'; return }
  }
  const id = generation
  decoding = hold.disabled = true
  const form = new FormData()
  form.append('frames', new Blob(frames), 'frames.gray')
  try {
    if (practice) {
      const index = practice.index
      form.append('index',String(index))
      form.append('phrase',practice.prompts[index])
      await request('/v1/calibrate',form)
      if (id !== generation) return
      lastSaved = index
      await refreshPractice(id)
      return
    }
    const data = await request('/v1/decode',form)
    if (id !== generation) return
    if (!data.text?.trim() || !Array.isArray(data.alternatives)) throw Error('No phrase detected. Try again.')
    const original = data.original || data.text
    if ([...original].length <= 240) latest = {clip: form.get('frames'), original}
    $('correct').hidden = !latest
    show([data.text,...data.alternatives])
    status.textContent = data.original ? 'Personalized result. Tap a word to correct it.'
      : 'Tap a word to correct it or choose a suggestion.'
  } catch(error) {
    if (id === generation) status.textContent = error.message
  } finally {
    if (id === generation) decoding = hold.disabled = false
  }
}
// Keep the exact upload only while its result is available for correction.
// Selecting a different beam changes the editor's draft, never the source label.
let latest = null
const draft = $('phraseEdit')
function savingEdit(busy) {
  draft.disabled = $('saveEdit').disabled = $('cancelEdit').disabled = busy
  $('saveEdit').textContent = busy ? 'Saving…' : 'Save & learn'
}
function closeEditor() {
  document.body.classList.remove('editing')
  savingEdit(false)
  draft.value = ''
  $('editor').hidden = true
  $('review').hidden = $('mode').disabled = false
  $('correct').hidden = !latest
  $('copy').hidden = $('result').hidden
  hold.hidden = !stream
}
function clearResult() {
  latest = null
  $('result').hidden = true
  $('text').textContent = ''
  $('choices').replaceChildren()
  closeEditor()
}
$('correct').onclick = () => editPhrase()
function editPhrase(range) {
  if (!latest || practice || active || decoding || !$('editor').hidden) return
  resetIdle()
  document.body.classList.add('editing')
  $('review').hidden = $('copy').hidden = hold.hidden = $('mode').disabled = true
  $('editor').hidden = false
  $('editNote').textContent = 'Saving keeps this mouth clip and the corrected phrase on your Mac for training.'
  status.textContent = ''
  draft.value = $('text').textContent
  draft.focus()
  if (range) draft.setSelectionRange(...range)
}
draft.oninput = resetIdle
$('cancelEdit').onclick = () => {
  if ($('cancelEdit').disabled || $('editor').hidden) return
  closeEditor()
  status.textContent = 'Tap a word to correct it or choose a suggestion.'
}
$('saveEdit').onclick = async () => {
  const source = latest
  if (!source || $('saveEdit').disabled || $('editor').hidden) return
  const phrase = draft.value.trim().replace(/\s+/g, ' ')
  if (!phrase || [...phrase].length > 240) {
    $('editNote').textContent = 'Enter a phrase of 1–240 characters.'
    draft.focus()
    return
  }
  const form = new FormData()
  form.append('frames', source.clip, 'frames.gray')
  form.append('original', source.original)
  form.append('phrase', phrase)
  resetIdle()
  savingEdit(true)
  try {
    const data = await request('/v1/correct', form)
    if (source !== latest) return
    if (data.saved !== true) throw Error('Couldn’t confirm the save. Please retry.')
    latest = null
    closeEditor()
    show([phrase])
    status.textContent = data.training === 'started' ? 'Saved. Training on your Mac.'
      : data.training === 'queued' ? 'Saved. Queued for training on your Mac.'
      : 'Saved on your Mac.'
  } catch (error) {
    if (source !== latest) return
    savingEdit(false)
    $('editNote').textContent = error.message
  }
}
function show(choices) {
  const line = $('text')
  if (!latest) line.textContent = choices[0]
  else {
    // Textarea selections use UTF-16 offsets, the same units as match.index.
    const tokens = choices[0].matchAll(/[\p{L}\p{N}\p{M}]+(?:['’\-][\p{L}\p{N}\p{M}]+)*|[^\p{L}\p{N}\p{M}]+/gu)
    line.replaceChildren(...Array.from(tokens, match=>{
      const word = match[0]
      if (!/[\p{L}\p{N}]/u.test(word)) return word
      const button = document.createElement('button')
      button.textContent = word
      button.onclick = () => editPhrase([match.index,match.index+word.length])
      return button
    }))
  }
  $('choices').replaceChildren(...choices.slice(1).map(text=>{
    const button = document.createElement('button')
    button.textContent = text
    button.onclick = ()=>show([text,...choices.filter(c=>c!==text)])
    return button
  }))
  $('result').hidden = $('copy').hidden = false
}
$('copy').onclick = async () => {
  try { await navigator.clipboard.writeText($('text').textContent); status.textContent = 'Copied' }
  catch { status.textContent = 'Select the text to copy it.' }
}
$('stop').onclick = stop
document.addEventListener('visibilitychange',()=>{ if (document.hidden) stop() })
window.addEventListener('pagehide',stop)
