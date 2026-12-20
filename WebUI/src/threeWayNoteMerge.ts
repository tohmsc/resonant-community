const MAX_MYERS_EDIT_DISTANCE = 1024;

type LineEdit = {
  baseStart: number;
  baseEnd: number;
  lines: string[];
};

function splitLines(text: string): string[] {
  return text === "" ? [] : text.split("\n");
}

function commonTwoPrefixLength(a: string[], b: string[]): number {
  const limit = Math.min(a.length, b.length);
  let i = 0;
  while (i < limit && a[i] === b[i]) {
    i += 1;
  }
  return i;
}

function commonTwoSuffixLength(a: string[], b: string[], prefixLen: number): number {
  const maxLen = Math.min(a.length, b.length) - prefixLen;
  let k = 0;
  while (k < maxLen && a[a.length - 1 - k] === b[b.length - 1 - k]) {
    k += 1;
  }
  return k;
}

function linesEqual(a: string[], b: string[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

function trimBlankEdgeLines(lines: string[]): string[] {
  let start = 0;
  let end = lines.length;
  while (start < end && lines[start] === "") start += 1;
  while (end > start && lines[end - 1] === "") end -= 1;
  return lines.slice(start, end);
}

function joinDivergentCores(serverCore: string[], draftCore: string[]): string[] {
  const cleanServer = trimBlankEdgeLines(serverCore);
  const cleanDraft = trimBlankEdgeLines(draftCore);
  if (cleanServer.length === 0) return cleanDraft;
  if (cleanDraft.length === 0) return cleanServer;
  return [...cleanServer, "", ...cleanDraft];
}

function followMyersSnake(
  base: string[],
  target: string[],
  prefixLen: number,
  bLen: number,
  tLen: number,
  startX: number,
  startY: number,
): number {
  let x = startX;
  let y = startY;
  while (x < bLen && y < tLen && base[prefixLen + x] === target[prefixLen + y]) {
    x += 1;
    y += 1;
  }
  return x;
}

function pickPrevMyersDiagonal(
  prev: Int32Array,
  step: number,
  k: number,
  bLen: number,
  tLen: number,
): number | null {
  const offset = step - 1;
  const leftX = k > -step ? prev[k - 1 + offset] : -1;
  const downX = k < step ? prev[k + 1 + offset] : -1;
  const canRight = leftX >= 0 && leftX < bLen;
  const canDown = downX >= 0 && downX - k <= tLen;
  if (!canRight && !canDown) return null;
  if (canRight && (!canDown || leftX + 1 > downX)) return k - 1;
  return k + 1;
}

function backtrackMyersPairs(
  trace: Int32Array[],
  d: number,
  prefixLen: number,
  bLen: number,
  tLen: number,
): Array<[number, number]> {
  const reversed: Array<[number, number]> = [];
  let x = bLen;
  let y = tLen;
  for (let step = d; step > 0; step -= 1) {
    const prev = trace[step - 1];
    const k = x - y;
    const prevK = pickPrevMyersDiagonal(prev, step, k, bLen, tLen);
    if (prevK === null) break;
    const prevX = prev[prevK + (step - 1)];
    const startX = prevK < k ? prevX + 1 : prevX;
    while (x > startX) {
      x -= 1;
      y -= 1;
      reversed.push([prefixLen + x, prefixLen + y]);
    }
    x = prevX;
    y = prevX - prevK;
  }
  while (x > 0 && y > 0) {
    x -= 1;
    y -= 1;
    reversed.push([prefixLen + x, prefixLen + y]);
  }
  reversed.reverse();
  return reversed;
}

function stepMyersRow(
  base: string[],
  target: string[],
  prefixLen: number,
  bLen: number,
  tLen: number,
  prev: Int32Array,
  d: number,
): { next: Int32Array; solved: boolean } {
  const next = new Int32Array(2 * d + 1).fill(-1);
  for (let k = -d; k <= d; k += 2) {
    const prevK = pickPrevMyersDiagonal(prev, d, k, bLen, tLen);
    if (prevK === null) continue;
    const prevX = prev[prevK + (d - 1)];
    const startX = prevK < k ? prevX + 1 : prevX;
    const endX = followMyersSnake(base, target, prefixLen, bLen, tLen, startX, startX - k);
    next[k + d] = endX;
    if (endX === bLen && endX - k === tLen) {
      return { next, solved: true };
    }
  }
  return { next, solved: false };
}

function computeMidLcsPairs(
  base: string[],
  target: string[],
  prefixLen: number,
  bLen: number,
  tLen: number,
): Array<[number, number]> | null {
  if (bLen <= 0 || tLen <= 0) return [];
  const x0 = followMyersSnake(base, target, prefixLen, bLen, tLen, 0, 0);
  const v0 = new Int32Array(1);
  v0[0] = x0;
  if (x0 === bLen && x0 === tLen) {
    return backtrackMyersPairs([v0], 0, prefixLen, bLen, tLen);
  }
  const trace: Int32Array[] = [v0];
  const maxD = Math.min(MAX_MYERS_EDIT_DISTANCE, bLen + tLen);
  for (let d = 1; d <= maxD; d += 1) {
    const step = stepMyersRow(base, target, prefixLen, bLen, tLen, trace[d - 1], d);
    if (step.solved) {
      return backtrackMyersPairs(trace, d, prefixLen, bLen, tLen);
    }
    trace.push(step.next);
  }
  return null;
}

function computeLcsPairs(base: string[], target: string[]): Array<[number, number]> | null {
  const prefixLen = commonTwoPrefixLength(base, target);
  const suffixLen = commonTwoSuffixLength(base, target, prefixLen);
  const bLen = base.length - prefixLen - suffixLen;
  const tLen = target.length - prefixLen - suffixLen;
  const midPairs = computeMidLcsPairs(base, target, prefixLen, bLen, tLen);
  if (midPairs === null) return null;
  const pairs: Array<[number, number]> = [];
  for (let i = 0; i < prefixLen; i += 1) {
    pairs.push([i, i]);
  }
  for (const pair of midPairs) {
    pairs.push(pair);
  }
  for (let k = 0; k < suffixLen; k += 1) {
    pairs.push([base.length - suffixLen + k, target.length - suffixLen + k]);
  }
  return pairs;
}

function buildLineEdits(base: string[], target: string[]): LineEdit[] | null {
  const pairs = computeLcsPairs(base, target);
  if (pairs === null) return null;
  const allPairs: Array<[number, number]> = [...pairs, [base.length, target.length]];
  const edits: LineEdit[] = [];
  let prevB = 0;
  let prevT = 0;
  for (const [bi, ti] of allPairs) {
    if (bi > prevB || ti > prevT) {
      edits.push({ baseStart: prevB, baseEnd: bi, lines: target.slice(prevT, ti) });
    }
    prevB = bi + 1;
    prevT = ti + 1;
  }
  return edits;
}

function editsOverlap(a: LineEdit, b: LineEdit): boolean {
  const aInsert = a.baseStart === a.baseEnd;
  const bInsert = b.baseStart === b.baseEnd;
  if (aInsert && bInsert) return a.baseStart === b.baseStart;
  if (aInsert) return a.baseStart > b.baseStart && a.baseStart < b.baseEnd;
  if (bInsert) return b.baseStart > a.baseStart && b.baseStart < a.baseEnd;
  return a.baseStart < b.baseEnd && b.baseStart < a.baseEnd;
}

function isEarlierEdit(a: LineEdit, b: LineEdit): boolean {
  if (a.baseStart !== b.baseStart) return a.baseStart < b.baseStart;
  return a.baseEnd <= b.baseEnd;
}

function pushSlice(out: string[], src: string[], from: number, to: number): void {
  for (let i = from; i < to; i += 1) {
    out.push(src[i]);
  }
}

function applyEditsToSpan(
  base: string[],
  spanStart: number,
  spanEnd: number,
  edits: LineEdit[],
): string[] {
  const out: string[] = [];
  let pos = spanStart;
  for (const edit of edits) {
    pushSlice(out, base, pos, edit.baseStart);
    out.push(...edit.lines);
    pos = edit.baseEnd;
  }
  pushSlice(out, base, pos, spanEnd);
  return out;
}

function mergeConflictLines(sLines: string[], dLines: string[]): string[] {
  if (linesEqual(sLines, dLines)) return sLines;
  const hPrefixLen = commonTwoPrefixLength(sLines, dLines);
  const hSuffixLen = commonTwoSuffixLength(sLines, dLines, hPrefixLen);
  const hPrefix = sLines.slice(0, hPrefixLen);
  const hSuffix = hSuffixLen > 0 ? sLines.slice(sLines.length - hSuffixLen) : [];
  const sCore = sLines.slice(hPrefixLen, sLines.length - hSuffixLen);
  const dCore = dLines.slice(hPrefixLen, dLines.length - hSuffixLen);
  return [...hPrefix, ...joinDivergentCores(sCore, dCore), ...hSuffix];
}

function collectConflictCluster(
  serverEdits: LineEdit[],
  draftEdits: LineEdit[],
  startSi: number,
  startDi: number,
): {
  nextSi: number;
  nextDi: number;
  clusterStart: number;
  clusterEnd: number;
  sCluster: LineEdit[];
  dCluster: LineEdit[];
} {
  let si = startSi + 1;
  let di = startDi + 1;
  const sCluster: LineEdit[] = [serverEdits[startSi]];
  const dCluster: LineEdit[] = [draftEdits[startDi]];
  const clusterStart = Math.min(serverEdits[startSi].baseStart, draftEdits[startDi].baseStart);
  let clusterEnd = Math.max(serverEdits[startSi].baseEnd, draftEdits[startDi].baseEnd);
  let grew = true;
  while (grew) {
    grew = false;
    const span: LineEdit = { baseStart: clusterStart, baseEnd: clusterEnd, lines: [] };
    if (si < serverEdits.length && editsOverlap(serverEdits[si], span)) {
      const next = serverEdits[si];
      sCluster.push(next);
      clusterEnd = Math.max(clusterEnd, next.baseEnd);
      si += 1;
      grew = true;
    } else if (di < draftEdits.length && editsOverlap(draftEdits[di], span)) {
      const next = draftEdits[di];
      dCluster.push(next);
      clusterEnd = Math.max(clusterEnd, next.baseEnd);
      di += 1;
      grew = true;
    }
  }
  return { nextSi: si, nextDi: di, clusterStart, clusterEnd, sCluster, dCluster };
}

function formatMergeConflict(sLines: string[], dLines: string[]): string[] {
  return ["<<<<<<< Saved", ...sLines, "=======", ...dLines, ">>>>>>> Draft"];
}

function isPureDeletionCluster(edits: LineEdit[]): boolean {
  return edits.length > 0 && edits.every((edit) => edit.lines.length === 0 && edit.baseEnd > edit.baseStart);
}

function lineCoveredByEdits(lineIndex: number, edits: LineEdit[]): boolean {
  return edits.some((edit) => lineIndex >= edit.baseStart && lineIndex < edit.baseEnd);
}

function mergePureDeletionCluster(
  baseLines: string[],
  cluster: {
    clusterStart: number;
    clusterEnd: number;
    sCluster: LineEdit[];
    dCluster: LineEdit[];
  },
): string[] | null {
  if (!isPureDeletionCluster(cluster.sCluster) || !isPureDeletionCluster(cluster.dCluster)) {
    return null;
  }
  const kept: string[] = [];
  for (let i = cluster.clusterStart; i < cluster.clusterEnd; i += 1) {
    if (!lineCoveredByEdits(i, cluster.sCluster) && !lineCoveredByEdits(i, cluster.dCluster)) {
      kept.push(baseLines[i]);
    }
  }
  return kept;
}

function mergeOverlappingCluster(
  baseLines: string[],
  cluster: {
    clusterStart: number;
    clusterEnd: number;
    sCluster: LineEdit[];
    dCluster: LineEdit[];
  },
): string[] {
  const sLines = applyEditsToSpan(baseLines, cluster.clusterStart, cluster.clusterEnd, cluster.sCluster);
  const dLines = applyEditsToSpan(baseLines, cluster.clusterStart, cluster.clusterEnd, cluster.dCluster);
  if (linesEqual(sLines, dLines)) return sLines;
  const pureDeletion = mergePureDeletionCluster(baseLines, cluster);
  if (pureDeletion !== null) return pureDeletion;
  if (sLines.length === 0 || dLines.length === 0) {
    const nonEmptyCluster = dLines.length === 0 ? cluster.sCluster : cluster.dCluster;
    if (nonEmptyCluster.every((edit) => edit.baseStart === edit.baseEnd)) {
      return nonEmptyCluster.flatMap((edit) => edit.lines);
    }
    return formatMergeConflict(sLines, dLines);
  }
  return mergeConflictLines(sLines, dLines);
}

function mergeLinesThreeWay(
  baseLines: string[],
  serverLines: string[],
  draftLines: string[],
): string {
  const serverEdits = buildLineEdits(baseLines, serverLines);
  const draftEdits = buildLineEdits(baseLines, draftLines);
  if (serverEdits === null || draftEdits === null) {
    return formatMergeConflict(serverLines, draftLines).join("\n");
  }
  const out: string[] = [];
  let basePos = 0;
  let si = 0;
  let di = 0;
  while (si < serverEdits.length && di < draftEdits.length) {
    const sEdit = serverEdits[si];
    const dEdit = draftEdits[di];
    if (!editsOverlap(sEdit, dEdit)) {
      if (isEarlierEdit(sEdit, dEdit)) {
        pushSlice(out, baseLines, basePos, sEdit.baseStart);
        out.push(...sEdit.lines);
        basePos = sEdit.baseEnd;
        si += 1;
      } else {
        pushSlice(out, baseLines, basePos, dEdit.baseStart);
        out.push(...dEdit.lines);
        basePos = dEdit.baseEnd;
        di += 1;
      }
      continue;
    }
    const cluster = collectConflictCluster(serverEdits, draftEdits, si, di);
    pushSlice(out, baseLines, basePos, cluster.clusterStart);
    out.push(...mergeOverlappingCluster(baseLines, cluster));
    basePos = cluster.clusterEnd;
    si = cluster.nextSi;
    di = cluster.nextDi;
  }
  while (si < serverEdits.length) {
    const sEdit = serverEdits[si];
    pushSlice(out, baseLines, basePos, sEdit.baseStart);
    out.push(...sEdit.lines);
    basePos = sEdit.baseEnd;
    si += 1;
  }
  while (di < draftEdits.length) {
    const dEdit = draftEdits[di];
    pushSlice(out, baseLines, basePos, dEdit.baseStart);
    out.push(...dEdit.lines);
    basePos = dEdit.baseEnd;
    di += 1;
  }
  pushSlice(out, baseLines, basePos, baseLines.length);
  return out.join("\n");
}

export function mergeNoteField(serverText: string, draftText: string, baseText: string): string {
  if (serverText === baseText || serverText === draftText) return draftText;
  if (draftText === baseText) return serverText;
  if (baseText.length === 0) {
    if (!draftText.trim()) return serverText;
    if (!serverText.trim()) return draftText;
  }
  return mergeLinesThreeWay(splitLines(baseText), splitLines(serverText), splitLines(draftText));
}
