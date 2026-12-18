/**
 * CoreSecurity.test.ets — local Hypium unit tests for the core layer.
 *
 * Pure functions only: redaction, URL validation, Base64 round-trip and
 * envelope framing. No HUKS/hardware involvement, so everything runs on
 * the local JSVM test target.
 */
import { describe, it, expect } from '@ohos/hypium';
import { redactSensitiveText } from '../../../main/ets/core/logging/SafeLogger';
import { RetryableInit } from '../../../main/ets/core/RetryableInit';
import { isAllowedMuseHost } from '../../../main/ets/core/constants/AppConfig';
import {
  encodeBase64,
  decodeBase64,
  utf8Encode,
  utf8Decode,
  packEnvelope,
  unpackEnvelope,
  EnvelopeParts,
  ENVELOPE_VERSION,
  IV_LENGTH_BYTES,
  GCM_TAG_LENGTH_BYTES
} from '../../../main/ets/core/security/HuksVault';

export default function coreSecurityTest() {
  describe('coreSecurity', () => {

    // ==================== redactSensitiveText ====================

    it('redactsPasswordQueryAndJson', 0, () => {
      const a: string = redactSensitiveText('login?user=bob&password=hunter2secret');
      expect(a.includes('hunter2secret')).assertFalse();
      expect(a.includes('password=')).assertTrue();

      const b: string = redactSensitiveText('{"password":"s3cr3t-value"}');
      expect(b.includes('s3cr3t-value')).assertFalse();

      const c: string = redactSensitiveText('pwd=abc12345');
      expect(c.includes('abc12345')).assertFalse();

      const d: string = redactSensitiveText('api_key=AKIA1234567890abcd');
      expect(d.includes('AKIA1234567890abcd')).assertFalse();
    });

    it('redactsBearerTokens', 0, () => {
      const out: string =
        redactSensitiveText('Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxIn0.sig');
      expect(out.includes('eyJhbGciOiJIUzI1NiJ9')).assertFalse();
      expect(out.includes('Bearer')).assertTrue();
      expect(out.includes('<REDACTED>')).assertTrue();
    });

    it('redactsCookieHeaders', 0, () => {
      const a: string = redactSensitiveText('Cookie: sessionid=abcdef0123456789; theme=dark');
      expect(a.includes('abcdef0123456789')).assertFalse();
      expect(a.includes('theme=dark')).assertFalse();
      expect(a.startsWith('Cookie:')).assertTrue();

      const b: string = redactSensitiveText('Set-Cookie: mgst_9f8e7d6c5b4a3210; Path=/');
      expect(b.includes('9f8e7d6c5b4a3210')).assertFalse();
      expect(b.startsWith('Set-Cookie:')).assertTrue();
    });

    it('redactsFullCookieHeaderLineThroughEndOfLine', 0, () => {
      // P2-APP-10: redaction must not stop at the first ';'.
      const out: string = redactSensitiveText('Cookie: a=1; b=2; c=3');
      expect(out.includes('b=2')).assertFalse();
      expect(out.includes('c=3')).assertFalse();
      expect(out.startsWith('Cookie:')).assertTrue();
      // Multi-line logs redact each header line independently.
      const multi: string = redactSensitiveText('Cookie: x=1; y=2\r\nUser-Agent: ok');
      expect(multi.includes('y=2')).assertFalse();
      expect(multi.includes('User-Agent: ok')).assertTrue();
    });

    it('redactsAuthorizationBasicCredentials', 0, () => {
      const out: string =
        redactSensitiveText('Authorization: Basic dXNlcjpwYXNzd29yZA==');
      expect(out.includes('dXNlcjpwYXNzd29yZA==')).assertFalse();
      expect(out.indexOf('Basic')).assertLargerOrEqual(0);
      expect(out.indexOf('<REDACTED>')).assertLargerOrEqual(0);
    });

    it('redactsBasicAuthUrls', 0, () => {
      const out: string = redactSensitiveText('GET https://alice:s3cretpw@muse.ai/api/v1/chats HTTP/1.1');
      expect(out.includes('s3cretpw')).assertFalse();
      expect(out.includes('alice')).assertFalse();
      expect(out.includes('muse.ai/api/v1/chats')).assertTrue();
      expect(out.includes('<REDACTED>@muse.ai')).assertTrue();
    });

    it('redactsQueryAndKeyTokens', 0, () => {
      const out: string =
        redactSensitiveText('https://muse.ai/subscribe?token=AbCdEf123456789012345678&plan=pro');
      expect(out.includes('AbCdEf123456789012345678')).assertFalse();
      expect(out.includes('plan=pro')).assertTrue();
    });

    it('redactsPathTokensInSubscriptionAndSignedUrls', 0, () => {
      // Subscription URL: the secret lives in the PATH, not the query.
      const sub: string =
        redactSensitiveText('fetch failed https://airport.example.test/sub/abcdef0123456789abcdef0123456789');
      expect(sub.includes('abcdef0123456789abcdef0123456789')).assertFalse();
      expect(sub.includes('airport.example.test/sub/')).assertTrue();

      // Signed image URL with a long token plus a file extension.
      const img: string =
        redactSensitiveText('img https://cdn.example.test/img/9f8e7d6c5b4a32109f8e7d6c.png ok');
      expect(img.includes('9f8e7d6c5b4a32109f8e7d6c')).assertFalse();
      expect(img.includes('cdn.example.test/img/')).assertTrue();
      expect(img.includes(' ok')).assertTrue();

      // Short, human-readable path segments survive untouched.
      const plain: string = 'GET https://muse.ai/api/v1/chats HTTP/1.1';
      expect(redactSensitiveText(plain)).assertEqual(plain);
    });

    it('redactsMgstTokens', 0, () => {
      const out: string = redactSensitiveText('auth ok, mgst_AAAABBBBCCCC1111');
      expect(out.includes('AAAABBBBCCCC1111')).assertFalse();
      expect(out.includes('mgst_')).assertTrue();
    });

    it('redactsCredentialUuids', 0, () => {
      const out: string =
        redactSensitiveText('uuid=123e4567-e89b-12d3-a456-426614174000 status=ok');
      expect(out.includes('123e4567-e89b-12d3-a456-426614174000')).assertFalse();
      expect(out.includes('status=ok')).assertTrue();
    });

    it('keepsBenignTextIntact', 0, () => {
      const plain: string = 'web engine initialized, 3 sockets, url=https://muse.ai/home';
      expect(redactSensitiveText(plain)).assertEqual(plain);

      const empty: string = redactSensitiveText('');
      expect(empty).assertEqual('');
    });

    // ==================== isAllowedMuseHost ====================

    it('allowsMuseHosts', 0, () => {
      expect(isAllowedMuseHost('https://muse.ai')).assertTrue();
      expect(isAllowedMuseHost('https://muse.ai/')).assertTrue();
      expect(isAllowedMuseHost('https://app.muse.ai/chats')).assertTrue();
      expect(isAllowedMuseHost('https://auth.muse.ai/login?x=1')).assertTrue();
      expect(isAllowedMuseHost('https://www.muse.ai/home#top')).assertTrue();
      expect(isAllowedMuseHost('https://MUSE.AI/path')).assertTrue();
      expect(isAllowedMuseHost('https://muse.ai:443')).assertTrue();
    });

    it('rejectsNonHttpsSchemes', 0, () => {
      expect(isAllowedMuseHost('http://muse.ai')).assertFalse();
      expect(isAllowedMuseHost('ftp://muse.ai')).assertFalse();
      expect(isAllowedMuseHost('file:///etc/passwd')).assertFalse();
    });

    it('rejectsHostSpoofing', 0, () => {
      expect(isAllowedMuseHost('https://evil-muse.ai')).assertFalse();
      expect(isAllowedMuseHost('https://muse.ai.evil.com')).assertFalse();
      expect(isAllowedMuseHost('https://muse.ai:8443@evil.com')).assertFalse();
      expect(isAllowedMuseHost('https://evil.test\\@muse.ai/')).assertFalse();
      expect(isAllowedMuseHost('https://evil.test%5c.muse.ai/')).assertFalse();
      expect(isAllowedMuseHost('https://muse.ai./')).assertFalse();
      expect(isAllowedMuseHost('https://muse.ai:70000/')).assertFalse();
      expect(isAllowedMuseHost('https://[::1]/')).assertFalse();
    });

    it('rejectsGarbageAndEmpty', 0, () => {
      expect(isAllowedMuseHost('')).assertFalse();
      expect(isAllowedMuseHost('javascript:alert(1)')).assertFalse();
      expect(isAllowedMuseHost('https://')).assertFalse();
      expect(isAllowedMuseHost('not a url')).assertFalse();
    });

    // ==================== Base64 & envelope framing ====================

    it('base64RoundTrip', 0, () => {
      const bytes: Uint8Array = new Uint8Array([0, 1, 2, 250, 251, 252, 253, 254, 255, 42, 7]);
      const encoded: string = encodeBase64(bytes);
      const decoded: Uint8Array = decodeBase64(encoded);
      expect(decoded.length).assertEqual(bytes.length);
      let same: boolean = true;
      for (let i = 0; i < bytes.length; i++) {
        if (decoded[i] !== bytes[i]) {
          same = false;
          break;
        }
      }
      expect(same).assertTrue();
    });

    it('base64RoundTripEmpty', 0, () => {
      const bytes: Uint8Array = new Uint8Array(0);
      const encoded: string = encodeBase64(bytes);
      const decoded: Uint8Array = decodeBase64(encoded);
      expect(decoded.length).assertEqual(0);
    });

    it('utf8RoundTrip', 0, () => {
      const text: string = 'huks1:vault-密码-🚀-end';
      const encoded: Uint8Array = utf8Encode(text);
      const decoded: string = utf8Decode(encoded);
      expect(decoded).assertEqual(text);
    });

    it('utf8EncodeAscii', 0, () => {
      const bytes: Uint8Array = utf8Encode('ABc');
      expect(bytes.length).assertEqual(3);
      expect(bytes[0]).assertEqual(65);
      expect(bytes[1]).assertEqual(66);
      expect(bytes[2]).assertEqual(99);
    });

    it('packUnpackEnvelopeRoundTrip', 0, () => {
      const iv: Uint8Array = new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
      const body: Uint8Array = new Uint8Array(32);
      for (let i = 0; i < 32; i++) {
        body[i] = i;
      }
      const envelope: Uint8Array = packEnvelope(ENVELOPE_VERSION, iv, body);

      // Framing: [version(1)][iv(12)][body(32)]
      expect(envelope.length).assertEqual(1 + IV_LENGTH_BYTES + body.length);
      expect(envelope[0]).assertEqual(ENVELOPE_VERSION);

      const parts: EnvelopeParts = unpackEnvelope(envelope);
      expect(parts.version).assertEqual(ENVELOPE_VERSION);
      expect(parts.iv.length).assertEqual(IV_LENGTH_BYTES);
      expect(parts.body.length).assertEqual(body.length);

      let ivSame: boolean = true;
      for (let i = 0; i < IV_LENGTH_BYTES; i++) {
        if (parts.iv[i] !== iv[i]) {
          ivSame = false;
          break;
        }
      }
      expect(ivSame).assertTrue();

      let bodySame: boolean = true;
      for (let i = 0; i < body.length; i++) {
        if (parts.body[i] !== body[i]) {
          bodySame = false;
          break;
        }
      }
      expect(bodySame).assertTrue();
    });

    it('unpackRejectsShortEnvelope', 0, () => {
      const tooShort: Uint8Array = new Uint8Array(1 + IV_LENGTH_BYTES + 4);
      let threw: boolean = false;
      try {
        unpackEnvelope(tooShort);
      } catch (err) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('unpackRejectsWrongVersion', 0, () => {
      const iv: Uint8Array = new Uint8Array(IV_LENGTH_BYTES);
      const body: Uint8Array = new Uint8Array(GCM_TAG_LENGTH_BYTES + 8);
      const envelope: Uint8Array = packEnvelope(ENVELOPE_VERSION, iv, body);
      envelope[0] = 99;
      let threw: boolean = false;
      try {
        unpackEnvelope(envelope);
      } catch (err) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('packRejectsWrongIvLength', 0, () => {
      const badIv: Uint8Array = new Uint8Array(8);
      const body: Uint8Array = new Uint8Array(16);
      let threw: boolean = false;
      try {
        packEnvelope(ENVELOPE_VERSION, badIv, body);
      } catch (err) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    it('packRejectsEmptyBody', 0, () => {
      const iv: Uint8Array = new Uint8Array(IV_LENGTH_BYTES);
      const body: Uint8Array = new Uint8Array(0);
      let threw: boolean = false;
      try {
        packEnvelope(ENVELOPE_VERSION, iv, body);
      } catch (err) {
        threw = true;
      }
      expect(threw).assertTrue();
    });

    // ==================== RetryableInit (P1-APP-9) ====================

    it('retryableInit_retriesAfterRejection', 0, async () => {
      const gate: RetryableInit = new RetryableInit();
      let attempts: number = 0;
      const failing: () => Promise<void> = (): Promise<void> => {
        attempts++;
        return Promise.reject(new Error('transient'));
      };
      let firstRejected: boolean = false;
      try {
        await gate.run(failing);
      } catch (err) {
        firstRejected = true;
      }
      expect(firstRejected).assertTrue();
      expect(attempts).assertEqual(1);
      expect(gate.isCompleted()).assertFalse();
      const succeeding: () => Promise<void> = (): Promise<void> => {
        attempts++;
        return Promise.resolve();
      };
      await gate.run(succeeding);
      expect(attempts).assertEqual(2);
      expect(gate.isCompleted()).assertTrue();
      // Completed gate never re-runs the initializer.
      await gate.run(failing);
      expect(attempts).assertEqual(2);
    });

    it('retryableInit_sharesInFlightAttempt', 0, async () => {
      const gate: RetryableInit = new RetryableInit();
      let attempts: number = 0;
      let releaseFn: () => void = (): void => {
      };
      let releaseReady: boolean = false;
      const initializer: () => Promise<void> = (): Promise<void> => {
        attempts++;
        return new Promise<void>((resolve: () => void): void => {
          releaseFn = resolve;
          releaseReady = true;
        });
      };
      const first: Promise<void> = gate.run(initializer);
      const second: Promise<void> = gate.run(initializer);
      expect(attempts).assertEqual(1);
      expect(first === second).assertTrue();
      if (releaseReady) {
        releaseFn();
      }
      await first;
      await second;
      expect(gate.isCompleted()).assertTrue();
    });
  });
}
