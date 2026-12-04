// Item 4, the other side: does a ProseMirror client accept what Elixir wrote?
//     node verify.mjs <dir with initial.bin, replace.bin, invalid.bin>
import { readFileSync } from 'node:fs'
import { join } from 'node:path'
import * as Y from 'yjs'
import { Schema } from 'prosemirror-model'
import { schema as basic } from 'prosemirror-schema-basic'
import { addListNodes } from 'prosemirror-schema-list'
import { yXmlFragmentToProseMirrorRootNode } from 'y-prosemirror'

const dir = process.argv[2]
const schema = new Schema({
  nodes: addListNodes(basic.spec.nodes, 'paragraph block*', 'block'),
  marks: basic.spec.marks
})

const ydoc = new Y.Doc()
const frag = ydoc.getXmlFragment('prosemirror')
const removed = []
ydoc.on('update', (_u, origin) => { if (origin) removed.push(String(origin.key || origin)) })

const show = (label) => {
  const node = yXmlFragmentToProseMirrorRootNode(frag, schema)
  let valid = 'valid'
  try { node.check() } catch (e) { valid = 'INVALID: ' + e.message }
  console.log(`${label}: ${valid}; ${node.childCount} blocks; ` +
    JSON.stringify(node.toJSON().content.map((b) => [b.type, b.attrs && b.attrs.level, (b.content || []).map((c) => c.text ? [c.text, (c.marks || []).map((m) => m.type)] : c.type)])))
}

Y.applyUpdate(ydoc, readFileSync(join(dir, 'initial.bin')))
show('initial')
Y.applyUpdate(ydoc, readFileSync(join(dir, 'replace.bin')))
show('replace')
Y.applyUpdate(ydoc, readFileSync(join(dir, 'invalid.bin')))
const before = frag.length
show('invalid')
console.log(`invalid: fragment had ${before} children, has ${frag.length} after the client read it; ` +
  `transactions the conversion made: ${JSON.stringify(removed)}`)
