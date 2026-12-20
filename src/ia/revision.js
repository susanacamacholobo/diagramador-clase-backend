const TIPOS = new Map([
  ['association', 'asociación'],
  ['directed-association', 'asociación dirigida'],
  ['aggregation', 'agregación'],
  ['composition', 'composición'],
  ['generalization', 'generalización'],
  ['realization', 'realización'],
  ['association-class', 'clase de asociación'],
]);

const CON_MULTIPLICIDAD = new Set([
  'association', 'directed-association', 'aggregation', 'composition', 'association-class',
]);

function pideRevisionGeneral(texto = '') {
  const pedido = texto.trim().toLowerCase().normalize('NFD').replace(/\p{M}/gu, '')
    .replace(/^(?:\*\*)?@ia(?:\*\*)?[\s,:]*/, '')
    .replace(/^[¿¡]+|[?!.]+$/g, '')
    .replace(/[:,]\s*citar? (?:las )?clases y relaciones(?: reales)?$/, '');

  const revision = /^(?:revisa|analiza|resume|dime como ves|como ves|que te parece) (?:el|este|mi) /;
  const objeto = pedido.replace(revision, '').replace(/^revision del /, '');
  return objeto !== pedido && /^(?:diagrama(?: uml)?|uml)(?: actual)?$/.test(objeto);
}

function esRegistro(valor) {
  return valor && typeof valor === 'object' && !Array.isArray(valor);
}

const etiqueta = (texto) => typeof texto === 'string' ? texto.trim().replace(/\s+/g, ' ') : '';

function listaBreve(elementos, maximo) {
  const visibles = elementos.slice(0, maximo).join(', ');
  const restantes = elementos.length - maximo;
  return restantes > 0 ? `${visibles} y ${restantes} más` : visibles;
}

function revisarDiagrama(doc) {
  if (!esRegistro(doc?.nodes) || !esRegistro(doc?.edges)) {
    return 'No recibí el diagrama abierto. Esperá a que cargue el editor y volvé a pedir la revisión.';
  }

  const idDiagrama = doc.diagrams?.[0]?.id;
  const nodos = new Map(Object.values(doc.nodes)
    .filter((nodo) => typeof nodo?.id === 'string' && (!idDiagrama || nodo.diagramId === idDiagrama))
    .map((nodo) => [nodo.id, etiqueta(nodo.name).slice(0, 100) || '(sin nombre)']));

  if (nodos.size === 0) return 'El diagrama abierto está vacío. Agregá una clase y volvé a pedir la revisión.';

  const relaciones = Object.values(doc.edges).filter((arista) =>
    arista && (!idDiagrama || arista.diagramId === idDiagrama) &&
    nodos.has(arista.source) && nodos.has(arista.target));

  const conectados = new Set();
  const sinMultiplicidad = [];
  const relacionesVisibles = [];
  for (const arista of relaciones) {
    const origen = nodos.get(arista.source);
    const destino = nodos.get(arista.target);
    const desde = etiqueta(arista.ends?.source?.multiplicity).slice(0, 16);
    const hasta = etiqueta(arista.ends?.target?.multiplicity).slice(0, 16);
    const tipo = TIPOS.get(arista.kind) ?? 'relación';
    const usaMultiplicidad = CON_MULTIPLICIDAD.has(arista.kind);
    conectados.add(arista.source);
    conectados.add(arista.target);

    if (usaMultiplicidad && (!desde || !hasta)) sinMultiplicidad.push(`${origen} – ${destino}`);
    if (relacionesVisibles.length < 5) {
      const nombre = etiqueta(arista.name).slice(0, 64);
      const extremos = usaMultiplicidad ? ` (${desde || 'sin indicar'} / ${hasta || 'sin indicar'})` : '';
      relacionesVisibles.push(`• ${origen} → ${destino} · ${tipo}${nombre ? ` «${nombre}»` : ''}${extremos}`);
    }
  }

  const aislados = [...nodos].filter(([id]) => !conectados.has(id)).map(([, nombre]) => nombre);
  return [
    'Revisión del UML actual',
    `Clases e interfaces (${nodos.size}): ${listaBreve([...nodos.values()], 8)}.`,
    relaciones.length === 0 ? 'Todavía no hay relaciones.' : `Relaciones (${relaciones.length}):`,
    ...relacionesVisibles,
    ...(relaciones.length > relacionesVisibles.length ? [`… y ${relaciones.length - relacionesVisibles.length} relaciones más.`] : []),
    ...(sinMultiplicidad.length > 0 ? [`Revisá las multiplicidades sin indicar en ${listaBreve(sinMultiplicidad, 3)}.`] : []),
    ...(aislados.length > 0 ? [`Elementos sin relaciones: ${listaBreve(aislados, 4)}. Confirmá si deben quedar independientes.`] : []),
  ].join('\n');
}

module.exports = { pideRevisionGeneral, revisarDiagrama };
