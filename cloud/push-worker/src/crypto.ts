const textEncoder = new TextEncoder();
const textDecoder = new TextDecoder();

function toArrayBuffer(bytes: Uint8Array): ArrayBuffer {
  const copy = new Uint8Array(bytes.byteLength);
  copy.set(bytes);
  return copy.buffer;
}

function toBinary(bytes: Uint8Array): string {
  let binary = '';
  const chunkSize = 0x8000;
  for (let offset = 0; offset < bytes.length; offset += chunkSize) {
    binary += String.fromCharCode(...bytes.subarray(offset, offset + chunkSize));
  }
  return binary;
}

export function encodeBase64Url(bytes: Uint8Array, padded = false): string {
  const encoded = btoa(toBinary(bytes)).replace(/\+/g, '-').replace(/\//g, '_');
  if (padded) {
    return encoded;
  }
  return encoded.replace(/=+$/g, '');
}

export function decodeBase64Url(value: string): Uint8Array {
  const normalized = value.replace(/-/g, '+').replace(/_/g, '/');
  const padded = normalized + '='.repeat((4 - normalized.length % 4) % 4);
  const binary = atob(padded);
  const bytes = new Uint8Array(binary.length);
  for (let index = 0; index < binary.length; index += 1) {
    bytes[index] = binary.charCodeAt(index);
  }
  return bytes;
}

export function randomBytes(size: number): Uint8Array {
  const bytes = new Uint8Array(size);
  crypto.getRandomValues(bytes);
  return bytes;
}

export async function sha256Hex(value: string): Promise<string> {
  const digest = await crypto.subtle.digest('SHA-256', textEncoder.encode(value));
  return Array.from(new Uint8Array(digest), (byte) => byte.toString(16).padStart(2, '0')).join('');
}

export class TokenCipher {
  private readonly keyPromise: Promise<CryptoKey>;

  public constructor(encodedKey: string) {
    const rawKey = decodeBase64Url(encodedKey);
    if (rawKey.length !== 32) {
      throw new Error('TOKEN_ENCRYPTION_KEY must decode to 32 bytes');
    }
    this.keyPromise = crypto.subtle.importKey(
      'raw',
      toArrayBuffer(rawKey),
      { name: 'AES-GCM', length: 256 },
      false,
      ['encrypt', 'decrypt'],
    );
  }

  public async encrypt(field: string, key: string, value: string): Promise<string> {
    if (!value) {
      return '';
    }
    const nonce = randomBytes(12);
    const ciphertext = await crypto.subtle.encrypt(
      {
        name: 'AES-GCM',
        iv: toArrayBuffer(nonce),
        additionalData: toArrayBuffer(textEncoder.encode(`${field}:${key}`)),
      },
      await this.keyPromise,
      toArrayBuffer(textEncoder.encode(value)),
    );
    const combined = new Uint8Array(nonce.length + ciphertext.byteLength);
    combined.set(nonce, 0);
    combined.set(new Uint8Array(ciphertext), nonce.length);
    return encodeBase64Url(combined, true);
  }

  public async decrypt(field: string, key: string, value: string): Promise<string> {
    if (!value) {
      return '';
    }
    const combined = decodeBase64Url(value);
    if (combined.length <= 12) {
      throw new Error('invalid encrypted value');
    }
    const plaintext = await crypto.subtle.decrypt(
      {
        name: 'AES-GCM',
        iv: toArrayBuffer(combined.subarray(0, 12)),
        additionalData: toArrayBuffer(textEncoder.encode(`${field}:${key}`)),
      },
      await this.keyPromise,
      toArrayBuffer(combined.subarray(12)),
    );
    return textDecoder.decode(plaintext);
  }
}

export function randomHex(size: number): string {
  return Array.from(randomBytes(size), (byte) => byte.toString(16).padStart(2, '0')).join('');
}
