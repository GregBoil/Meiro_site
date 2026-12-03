const maxQPayBodyBytes = 64 * 1024;

export class QPayBodyTooLarge extends Error {}

export async function readQPayBody(request: Request): Promise<Uint8Array> {
  const length = request.headers.get("content-length");
  if (length && Number(length) > maxQPayBodyBytes) throw new QPayBodyTooLarge();
  if (!request.body) return new Uint8Array();

  const reader = request.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  try {
    while (true) {
      const { done, value } = await reader.read();
      if (done) break;
      size += value.length;
      if (size > maxQPayBodyBytes) {
        void reader.cancel().catch(() => {});
        throw new QPayBodyTooLarge();
      }
      chunks.push(value);
    }
  } finally {
    reader.releaseLock();
  }

  const body = new Uint8Array(size);
  let offset = 0;
  for (const chunk of chunks) {
    body.set(chunk, offset);
    offset += chunk.length;
  }
  return body;
}

export async function readQPayJson(request: Request) {
  return JSON.parse(new TextDecoder("utf-8", { fatal: true }).decode(await readQPayBody(request)));
}
