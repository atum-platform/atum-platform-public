Run `node scripts/prepare-apple-root.mjs` at the repository root before building.

Apple public trust anchor, downloaded 2026-11-10 from
https://www.apple.com/certificateauthority/AppleRootCA-G3.cer.

DER SHA-256: `63343abfb89a6a03ebb57e9b3f5fa7be7c4f5c756f3017b3a8c488c3653e9179`.
`root-ca.ts` embeds exactly these DER bytes for Next serverless tracing. This is
public certificate material, not a private key. Only G3 is trusted for this path.
Verify with `openssl x509 -inform DER -in AppleRootCA-G3.cer -noout -subject -fingerprint -sha256`.
Official verifier: https://github.com/apple/app-store-server-library-node.
Online OCSP checks stay on. No Xcode/LocalTesting verifier is ever constructed.
