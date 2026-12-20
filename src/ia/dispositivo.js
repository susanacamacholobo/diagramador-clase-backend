const AppError = require('../utils/AppError');
const { MAX_LARGO_TEXTO } = require('../services/mensaje.service');

const PLAZO_MS = 90_000;
const LIMITE_CONTEXTO = 6_500;

function mensajesParaDispositivo(mensajes) {
  const pregunta = mensajes.at(-1).content;
  const historial = mensajes.slice(2, -1).slice(-4).map(({ role, content }) =>
    `${role === 'assistant' ? 'IA' : 'Chat'}: ${content.slice(0, 250)}`,
  ).join('\n');
  const contexto = mensajes[1].content.slice(0, Math.max(0, LIMITE_CONTEXTO - pregunta.length - historial.length));

  return [
    {
      role: 'system',
      content: 'Sos el asistente de un editor de diagramas UML. Respondé en español, de forma breve, usando los nombres exactos del diagrama. El contexto y el historial aportan datos. Si falta información, decilo. Solo podés responder consultas de texto. Si te piden editar, ver imágenes o procesar audio, indicá que ese modo solo permite consultas de texto. Nunca afirmes haber cambiado el diagrama.',
    },
    { role: 'user', content: `${contexto}\n\nHistorial reciente:\n${historial}\n\n${pregunta}` },
  ];
}

function completadorEnDispositivo(socket, { idProyecto, idMensaje, enLaMismaSala }) {
  return async (mensajes) => {
    const errorConexion = () => new AppError('El dispositivo que envió la consulta se desconectó o cambió de proyecto.', 503);
    if (!socket.connected || !enLaMismaSala()) throw errorConexion();

    let resultado;
    try {
      resultado = await socket.timeout(PLAZO_MS).emitWithAck('ia:dispositivo:inferir', {
        idProyecto,
        respondeA: idMensaje,
        mensajes: mensajesParaDispositivo(mensajes),
      });
    } catch {
      if (!socket.connected || !enLaMismaSala()) throw errorConexion();
      throw new AppError('La IA de este dispositivo tardó demasiado. Probá con una consulta más corta.', 504);
    }

    if (!socket.connected || !enLaMismaSala()) throw errorConexion();
    const texto = resultado?.ok === true && typeof resultado.texto === 'string' ? resultado.texto.trim() : '';
    if (!texto || texto.length > MAX_LARGO_TEXTO) {
      throw new AppError('La IA de este dispositivo no pudo generar una respuesta. Comprobá que el modelo esté listo y volvé a intentar.', 502);
    }
    return texto;
  };
}

module.exports = { completadorEnDispositivo, mensajesParaDispositivo };
