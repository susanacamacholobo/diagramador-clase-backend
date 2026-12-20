const AppError = require('../utils/AppError');
const { MAX_LARGO_TEXTO } = require('../services/mensaje.service');
const { pideRevisionGeneral, revisarDiagrama } = require('./revision');

const PLAZO_MS = 90_000;
const LIMITE_CONTEXTO = 6_500;

const metrica = (valor, maximo) => Number.isSafeInteger(valor) && valor >= 0 && valor <= maximo ? valor : null;

function mensajesParaDispositivo(mensajes) {
  const pregunta = mensajes.at(-1).content;
  // Los turnos anteriores de IA pueden describir un diagrama que ya cambió.
  const sobreElDiagrama = /\b(?:uml|diagramas?|clases?|relaci[oó]n(?:es)?|multiplicidad(?:es)?)\b/i.test(pregunta);
  const historial = mensajes.slice(2, -1).slice(-4)
    .filter(({ role }) => !(sobreElDiagrama && role === 'assistant'))
    .map(({ role, content }) => `${role === 'assistant' ? 'IA' : 'Chat'}: ${content.slice(0, 250)}`)
    .join('\n');
  const contexto = mensajes[1].content.slice(0, Math.max(0, LIMITE_CONTEXTO - pregunta.length - historial.length));

  return [
    {
      role: 'system',
      content: 'Sos el asistente de un editor UML y recibís los datos del DIAGRAMA ACTUAL en texto. Respondé en español y empezá por la respuesta. Si te piden revisar el UML, nombrá las clases y relaciones pertinentes y señalá un hallazgo concreto del diagrama. Usá el DIAGRAMA ACTUAL para responder sobre el UML y el historial para entender la pregunta. Si falta un dato, indicá cuál. Nunca inventes elementos ni afirmes haber editado el diagrama.',
    },
    { role: 'user', content: `${contexto}\n\nHistorial reciente:\n${historial}\n\nPREGUNTA ACTUAL\n${pregunta}` },
  ];
}

function completadorEnDispositivo(socket, { idProyecto, idMensaje, enLaMismaSala, pregunta, contenido }) {
  return async (mensajes) => {
    const errorConexion = () => new AppError('El dispositivo que envió la consulta se desconectó o cambió de proyecto.', 503);
    if (!socket.connected || !enLaMismaSala()) throw errorConexion();

    if (pideRevisionGeneral(pregunta)) {
      return { texto: revisarDiagrama(contenido), metadatosIa: { origen: 'revision-uml' } };
    }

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
    return {
      texto,
      metadatosIa: {
        origen: 'qwen',
        tokens: metrica(resultado.tokens, 4096),
        duracionMs: metrica(resultado.duracionMs, PLAZO_MS),
      },
    };
  };
}

module.exports = { completadorEnDispositivo, mensajesParaDispositivo };
