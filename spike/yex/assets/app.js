import * as Y from 'yjs'
import { Socket } from 'phoenix'
import { PhoenixChannelProvider } from 'y-phoenix-channel'
import { yCollab } from 'y-codemirror.next'
import { EditorView, basicSetup } from 'codemirror'
import { EditorState, RangeSetBuilder } from '@codemirror/state'
import { Decoration, ViewPlugin } from '@codemirror/view'
import { markdown } from '@codemirror/lang-markdown'

const params = new URLSearchParams(location.search)
const docName = params.get('doc') || 'demo'
const name = params.get('name') || 'tab-' + Math.floor(Math.random() * 1000)
const colors = ['#30bced', '#6eeb83', '#ee6352', '#9ac2c9', '#8acb88']
const color = colors[Math.floor(Math.random() * colors.length)]

const ydoc = new Y.Doc()
const ytext = ydoc.getText('codemirror')
const authors = ydoc.getMap('authors')
const socket = new Socket('/socket')
socket.connect()
// disableBc: without it two tabs of one browser sync through BroadcastChannel and the
// server is not on the path being measured.
const provider = new PhoenixChannelProvider(socket, 'doc:' + docName, ydoc, { disableBc: true })
provider.awareness.setLocalStateField('user', { name, color, colorLight: color + '33' })

const logEl = document.getElementById('log')
const log = (line) => {
  const t = new Date().toISOString().slice(11, 23)
  logEl.textContent = `${t} ${line}\n` + logEl.textContent.slice(0, 8000)
}

const spike = {
  name,
  latencies: [],
  synced: null,
  statuses: [],
  attributed: [],
  sleep: (ms) => new Promise((r) => setTimeout(r, ms)),
  text: () => ytext.toString(),
  stats () {
    const a = [...this.latencies].sort((x, y) => x - y)
    const q = (p) => a.length ? a[Math.min(a.length - 1, Math.floor(p * a.length))].toFixed(1) : null
    return { n: a.length, p50: q(0.5), p90: q(0.9), p99: q(0.99), max: a.length ? a[a.length - 1].toFixed(1) : null }
  },
  // Types `n` stamped tokens through the editor, one every `everyMs`, at random places.
  async burst (n, everyMs, tag = name) {
    for (let i = 0; i < n; i++) {
      const stamp = (performance.timeOrigin + performance.now()).toFixed(3)
      const len = view.state.doc.length
      const at = Math.floor(Math.random() * (len + 1))
      view.dispatch({ changes: { from: at, insert: `[${tag}:${stamp}]` } })
      await this.sleep(everyMs)
    }
    return 'done'
  }
}
window.spike = spike

provider.on('status', (e) => {
  spike.statuses.push([e.status, performance.now().toFixed(1)])
  document.getElementById('status').textContent = `${name}: ${e.status}`
  log('status ' + e.status)
})
provider.on('sync', (s) => {
  if (s && spike.synced === null) {
    spike.synced = performance.now()
    log(`synced ${spike.synced.toFixed(1)} ms after navigation start, ${ytext.length} chars`)
  }
})

ytext.observe((event) => {
  const tr = event.transaction
  if (tr.local) return
  const now = performance.timeOrigin + performance.now()
  for (const d of event.delta) {
    if (typeof d.insert === 'string') {
      for (const m of d.insert.matchAll(/\[([\w-]+):(\d+\.\d+)\]/g)) spike.latencies.push(now - parseFloat(m[2]))
    }
  }
  // Which client ids moved in this transaction: that, not the origin, is what travels.
  const moved = []
  for (const [client, clock] of tr.afterState) {
    if ((tr.beforeState.get(client) || 0) !== clock) moved.push(client)
  }
  for (const client of moved) {
    const who = authors.get(String(client))
    if (who) {
      spike.attributed.push({ client, who, origin: String(tr.origin && tr.origin.constructor && tr.origin.constructor.name) })
      log(`edit by ${who} (client ${client}); transaction origin here: ${tr.origin && tr.origin.constructor ? tr.origin.constructor.name : tr.origin}`)
    }
  }
})

// Marks every live character whose item belongs to a client id named in `authors`.
// Walks Y.Text's item list, which y-prosemirror's attribution also reads.
function agentRanges () {
  const out = []
  let pos = 0
  for (let item = ytext._start; item !== null; item = item.right) {
    if (!item.deleted && item.countable) {
      const who = authors.get(String(item.id.client))
      if (who) out.push([pos, pos + item.length, who])
      pos += item.length
    }
  }
  return out
}

const attribution = ViewPlugin.fromClass(class {
  constructor (view) { this.decorations = this.build(view) }
  update (u) { if (u.docChanged || u.transactions.length) this.decorations = this.build(u.view) }
  build (view) {
    const b = new RangeSetBuilder()
    const len = view.state.doc.length
    for (const [from, to, who] of agentRanges()) {
      if (to <= len && from < to) b.add(from, to, Decoration.mark({ class: 'agent-edit', attributes: { title: who } }))
    }
    return b.finish()
  }
}, { decorations: (v) => v.decorations })

const view = new EditorView({
  state: EditorState.create({
    doc: ytext.toString(),
    extensions: [basicSetup, markdown(), yCollab(ytext, provider.awareness), attribution]
  }),
  parent: document.getElementById('editor')
})
spike.view = view
spike.provider = provider
spike.ydoc = ydoc
