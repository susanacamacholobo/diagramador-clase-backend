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
      return { ok: true, texto: '  Libro.  ' };
    },
  };
  assert.equal(await completadorEnDispositivo(socket, referencia)(mensajes), 'Libro.');
});

test('limita el contexto y conserva la pregunta completa para un modelo pequeño', () => {
  const entrada = [mensajes[0], { role: 'system', content: 'x'.repeat(80_000) }, mensajes[2]];
  const prompt = mensajesParaDispositivo(entrada);
  assert.ok(prompt[1].content.length < 6600);
  assert.ok(prompt[1].content.endsWith(mensajes[2].content));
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
