const { test } = require('node:test');
const assert = require('node:assert/strict');

process.env.DATABASE_URL ||= 'postgresql://unused:unused@localhost:5432/test';
process.env.JWT_SECRET ||= 'test';

const { completadorEnDispositivo, mensajesParaDispositivo } = require('./dispositivo');

const mensajes = [
  { role: 'system', content: 'Instrucciones del chat.' },
  { role: 'system', content: 'Clase Libro con atributo titulo.' },
  { role: 'user', content: '¿Qué clase tiene titulo?' },
];
const referencia = { idProyecto: 'uml', idMensaje: 'pregunta', enLaMismaSala: () => true };

test('envía el contexto de texto al socket solicitante y acepta su respuesta', async () => {
  const socket = {
    connected: true,
    timeout(ms) { assert.equal(ms, 90_000); return this; },
    async emitWithAck(evento, payload) {
      assert.equal(evento, 'ia:dispositivo:inferir');
      assert.equal(payload.idProyecto, 'uml');
      assert.equal(payload.respondeA, 'pregunta');
      assert.deepEqual(payload.mensajes.map((m) => m.role), ['system', 'user']);
      assert.match(payload.mensajes[1].content, /Clase Libro con atributo titulo/);
      assert.equal(payload.tools, undefined);
      return { ok: true, texto: '  Libro.  ', tokens: 7, duracionMs: 1250, origen: 'openai' };
    },
  };
  assert.deepEqual(await completadorEnDispositivo(socket, referencia)(mensajes), {
    texto: 'Libro.', metadatosIa: { origen: 'qwen', tokens: 7, duracionMs: 1250 },
  });
});

test('limita el contexto y conserva la pregunta completa para un modelo pequeño', () => {
  const entrada = [mensajes[0], { role: 'system', content: 'x'.repeat(80_000) }, mensajes[2]];
  const prompt = mensajesParaDispositivo(entrada);
  assert.ok(prompt[1].content.length < 6600);
  assert.ok(prompt[1].content.endsWith(mensajes[2].content));
});

test('revisa el UML de la consulta y no repite las respuestas anteriores del modelo', async () => {
  const socket = {
    connected: true,
    timeout() { assert.fail('La revisión general se calcula con los datos del diagrama'); },
  };
  const contenido = {
    diagrams: [{ id: 'd_main' }],
    nodes: {
      cliente: { id: 'cliente', diagramId: 'd_main', name: 'Cliente' },
      pedido: { id: 'pedido', diagramId: 'd_main', name: 'Pedido' },
      factura: { id: 'factura', diagramId: 'd_main', name: 'Factura' },
      ajeno: { id: 'ajeno', diagramId: 'd_otra', name: 'WhatsApp' },
    },
    edges: {
      compra: {
        diagramId: 'd_main', kind: 'association', source: 'cliente', target: 'pedido',
        ends: { source: { multiplicity: '1' }, target: { multiplicity: null } },
      },
    },
  };

  for (const pregunta of ['@IA Dime como ves el diagrama', '@IA revisa el UML actual: citar clases y relaciones reales']) {
    const { texto, metadatosIa } = await completadorEnDispositivo(socket, { ...referencia, pregunta, contenido })(mensajes);
    assert.deepEqual(metadatosIa, { origen: 'revision-uml' });
    assert.match(texto, /Cliente → Pedido · asociación \(1 \/ sin indicar\)/);
    assert.match(texto, /Revisá las multiplicidades sin indicar en Cliente – Pedido/);
    assert.match(texto, /Elementos sin relaciones: Factura/);
    assert.doesNotMatch(texto, /WhatsApp|Clase Libro/);
  }

  const pregunta = '@IA ¿Qué multiplicidad tiene la relación Cliente–Pedido?';
  const [instrucciones, contexto, turno] = mensajes;
  let prompt;
  const socketGenerativo = {
    connected: true,
    timeout() { return this; },
    emitWithAck(_evento, payload) {
      prompt = payload.mensajes[1].content;
      return { ok: true, texto: '1.' };
    },
  };
  const completar = completadorEnDispositivo(socketGenerativo, { ...referencia, pregunta, contenido });
  assert.deepEqual(await completar([
    instrucciones, contexto,
    { role: 'assistant', content: 'No veo el diagrama de WhatsApp.' },
    { ...turno, content: pregunta },
  ]), { texto: '1.', metadatosIa: { origen: 'qwen', tokens: null, duracionMs: null } });
  assert.doesNotMatch(prompt, /WhatsApp/);
  assert.match(prompt, /Clase Libro/);
  assert.ok(prompt.endsWith(pregunta));
});

test('distingue un diagrama vacío de una consulta sin datos del editor', async () => {
  const socket = { connected: true };
  const pregunta = '@IA revisa el UML actual';
  const revisar = (contenido) => completadorEnDispositivo(socket, { ...referencia, pregunta, contenido })(mensajes);
  assert.match((await revisar({ nodes: {}, edges: {} })).texto, /está vacío/);
  assert.match((await revisar(undefined)).texto, /No recibí el diagrama/);
});

test('descarta una respuesta si se perdió la sala, incluso con un acuse válido', async () => {
  let enSala = true;
  const socket = {
    connected: true,
    timeout() { return this; },
    async emitWithAck() { enSala = false; return { ok: true, texto: 'Libro.' }; },
  };
  await assert.rejects(completadorEnDispositivo(socket, { ...referencia, enLaMismaSala: () => enSala })(mensajes), /cambió de proyecto/);
});

test('el rechazo del dispositivo y los textos excesivos producen un error de la IA local', async () => {
  const socket = { connected: true, timeout() { return this; } };
  for (const ack of [{ ok: false }, { ok: true, texto: '' }, { ok: true, texto: 'a'.repeat(4001) }]) {
    socket.emitWithAck = async () => ack;
    await assert.rejects(completadorEnDispositivo(socket, referencia)(mensajes), /este dispositivo no pudo generar/);
  }
});
