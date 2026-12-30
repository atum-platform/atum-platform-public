const VERSION = 10;
const SIZE = VERSION * 4 + 17;
const DATA_CODEWORDS = 274;
const EC_CODEWORDS = 18;
const ALIGNMENT = [6, 28, 50];

function multiply(left: number, right: number) {
  let result = 0;
  for (let i = 7; i >= 0; i -= 1) {
    result = (result << 1) ^ ((result >>> 7) * 0x11d);
    result ^= ((right >>> i) & 1) * left;
  }
  return result;
}

function divisor(degree: number) {
  const result = Array<number>(degree).fill(0);
  result[degree - 1] = 1;
  let root = 1;
  for (let i = 0; i < degree; i += 1) {
    for (let j = 0; j < degree; j += 1) {
      result[j] = multiply(result[j]!, root);
      if (j + 1 < degree) result[j] = result[j]! ^ result[j + 1]!;
    }
    root = multiply(root, 2);
  }
  return result;
}

function remainder(data: number[], polynomial: number[]) {
  const result = Array<number>(polynomial.length).fill(0);
  for (const value of data) {
    const factor = value ^ result.shift()!;
    result.push(0);
    for (let i = 0; i < result.length; i += 1) result[i] = result[i]! ^ multiply(polynomial[i]!, factor);
  }
  return result;
}

function appendBits(bits: number[], value: number, length: number) {
  for (let i = length - 1; i >= 0; i -= 1) bits.push((value >>> i) & 1);
}

function qrCodewords(text: string) {
  const bytes = [...new TextEncoder().encode(text)];
  if (bytes.length > 271) throw new Error("Invite URL is too long for the local QR encoder");
  const bits: number[] = [];
  appendBits(bits, 0b0100, 4);
  appendBits(bits, bytes.length, 16);
  for (const byte of bytes) appendBits(bits, byte, 8);
  appendBits(bits, 0, Math.min(4, DATA_CODEWORDS * 8 - bits.length));
  while (bits.length % 8) bits.push(0);
  const data: number[] = [];
  for (let i = 0; i < bits.length; i += 8) data.push(Number.parseInt(bits.slice(i, i + 8).join(""), 2));
  for (let pad = 0; data.length < DATA_CODEWORDS; pad += 1) data.push(pad % 2 ? 0x11 : 0xec);

  const lengths = [68, 68, 69, 69];
  const blocks: number[][] = [];
  let offset = 0;
  const generator = divisor(EC_CODEWORDS);
  const errorBlocks: number[][] = [];
  for (const length of lengths) {
    const block = data.slice(offset, offset + length);
    blocks.push(block);
    errorBlocks.push(remainder(block, generator));
    offset += length;
  }
  const result: number[] = [];
  for (let i = 0; i < 69; i += 1) for (const block of blocks) if (i < block.length) result.push(block[i]!);
  for (let i = 0; i < EC_CODEWORDS; i += 1) for (const block of errorBlocks) result.push(block[i]!);
  return result;
}

function maskBit(mask: number, row: number, column: number) {
  const variants = [
    (row + column) % 2 === 0,
    row % 2 === 0,
    column % 3 === 0,
    (row + column) % 3 === 0,
    (Math.floor(row / 2) + Math.floor(column / 3)) % 2 === 0,
    (row * column) % 2 + (row * column) % 3 === 0,
    ((row * column) % 2 + (row * column) % 3) % 2 === 0,
    ((row + column) % 2 + (row * column) % 3) % 2 === 0,
  ];
  return variants[mask]!;
}

function bchRemainder(value: number, polynomial: number, shifts: number) {
  let result = value << shifts;
  const polynomialBits = 32 - Math.clz32(polynomial);
  while (result && 32 - Math.clz32(result) >= polynomialBits) {
    result ^= polynomial << (32 - Math.clz32(result) - polynomialBits);
  }
  return result;
}

function buildMatrix(codewords: number[], mask: number) {
  const modules = Array.from({ length: SIZE }, () => Array<boolean>(SIZE).fill(false));
  const fixed = Array.from({ length: SIZE }, () => Array<boolean>(SIZE).fill(false));
  const set = (row: number, column: number, dark: boolean) => {
    if (row >= 0 && row < SIZE && column >= 0 && column < SIZE) {
      modules[row]![column] = dark;
      fixed[row]![column] = true;
    }
  };
  const finder = (centerRow: number, centerColumn: number) => {
    for (let row = -4; row <= 4; row += 1) for (let column = -4; column <= 4; column += 1) {
      const distance = Math.max(Math.abs(row), Math.abs(column));
      set(centerRow + row, centerColumn + column, distance !== 2 && distance !== 4);
    }
  };
  finder(3, 3); finder(3, SIZE - 4); finder(SIZE - 4, 3);
  for (let i = 0; i < SIZE; i += 1) {
    if (!fixed[6]![i]) set(6, i, i % 2 === 0);
    if (!fixed[i]![6]) set(i, 6, i % 2 === 0);
  }
  for (const row of ALIGNMENT) for (const column of ALIGNMENT) {
    if ((row === 6 && (column === 6 || column === SIZE - 7)) || (row === SIZE - 7 && column === 6)) continue;
    for (let y = -2; y <= 2; y += 1) for (let x = -2; x <= 2; x += 1) {
      set(row + y, column + x, Math.max(Math.abs(x), Math.abs(y)) !== 1);
    }
  }
  const versionRemainder = bchRemainder(VERSION, 0x1f25, 12);
  const versionBits = (VERSION << 12) | versionRemainder;
  for (let i = 0; i < 18; i += 1) {
    const dark = ((versionBits >>> i) & 1) !== 0;
    const a = SIZE - 11 + (i % 3);
    const b = Math.floor(i / 3);
    set(b, a, dark); set(a, b, dark);
  }
  const formatData = (0b01 << 3) | mask;
  const formatBits = ((formatData << 10) | bchRemainder(formatData, 0x537, 10)) ^ 0x5412;
  const format = (index: number) => ((formatBits >>> index) & 1) !== 0;
  for (let i = 0; i <= 5; i += 1) set(i, 8, format(i));
  set(7, 8, format(6)); set(8, 8, format(7)); set(8, 7, format(8));
  for (let i = 9; i < 15; i += 1) set(8, 14 - i, format(i));
  for (let i = 0; i < 8; i += 1) set(8, SIZE - 1 - i, format(i));
  for (let i = 8; i < 15; i += 1) set(SIZE - 15 + i, 8, format(i));
  set(SIZE - 8, 8, true);

  const dataBits: number[] = [];
  for (const codeword of codewords) appendBits(dataBits, codeword, 8);
  let bit = 0;
  let upward = true;
  for (let right = SIZE - 1; right >= 1; right -= 2) {
    if (right === 6) right = 5;
    for (let step = 0; step < SIZE; step += 1) {
      const row = upward ? SIZE - 1 - step : step;
      for (let offset = 0; offset < 2; offset += 1) {
        const column = right - offset;
        if (fixed[row]![column]) continue;
        modules[row]![column] = Boolean(dataBits[bit++] ?? 0) !== maskBit(mask, row, column);
      }
    }
    upward = !upward;
  }
  return modules;
}

function penalty(modules: boolean[][]) {
  let score = 0;
  for (let row = 0; row < SIZE; row += 1) for (let column = 0; column < SIZE; column += 1) {
    if (row + 1 < SIZE && column + 1 < SIZE) {
      const value = modules[row]![column];
      if (value === modules[row + 1]![column] && value === modules[row]![column + 1] && value === modules[row + 1]![column + 1]) score += 3;
    }
    if (column >= 6 && modules[row]!.slice(column - 6, column + 1).map(Number).join("") === "1011101") score += 40;
    if (row >= 6 && Array.from({ length: 7 }, (_, i) => Number(modules[row - 6 + i]![column])).join("") === "1011101") score += 40;
  }
  for (const line of [...modules, ...Array.from({ length: SIZE }, (_, column) => modules.map((row) => row[column]!))]) {
    let run = 1;
    for (let i = 1; i < SIZE; i += 1) {
      if (line[i] === line[i - 1]) run += 1;
      else { if (run >= 5) score += run - 2; run = 1; }
    }
    if (run >= 5) score += run - 2;
  }
  const dark = modules.flat().filter(Boolean).length;
  score += Math.floor(Math.abs(dark * 20 - SIZE * SIZE * 10) / (SIZE * SIZE)) * 10;
  return score;
}

function qrMatrix(text: string, forcedMask?: number) {
  const codewords = qrCodewords(text);
  if (forcedMask !== undefined) return buildMatrix(codewords, forcedMask);
  let best = buildMatrix(codewords, 0);
  let bestPenalty = penalty(best);
  for (let mask = 1; mask < 8; mask += 1) {
    const candidate = buildMatrix(codewords, mask);
    const candidatePenalty = penalty(candidate);
    if (candidatePenalty < bestPenalty) { best = candidate; bestPenalty = candidatePenalty; }
  }
  return best;
}

export function qrPath(text: string) {
  return qrMatrix(text).flatMap((row, y) => row.flatMap((dark, x) => dark ? [`M${x + 4} ${y + 4}h1v1h-1z`] : [])).join("");
}

export const QR_VIEWBOX_SIZE = SIZE + 8;
