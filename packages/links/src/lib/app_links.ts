// Verified https links into the Verde phone apps: Android App Links and iOS Universal Links
// for https://verdeai.link/open/<slug>. Both files are public and must be served without redirects.

export const androidPackage = 'dev.verdeai.app'
export const playStoreUrl = 'https://play.google.com/store/apps/details?id=' + androidPackage
const iosAppId = '38GQPVTPNT.dev.verdeai.app'
const openPaths = '/open/*'

// SHA-256 of every certificate an installed Android build can be signed with: the Play app signing
// key (builds installed from Play) and the upload key (builds sideloaded from the CI bundle).
export const androidCertificates = [
  // Play app signing key.
  '13:E0:4D:F7:6A:10:8E:6D:F2:60:76:02:66:9D:0F:F1:F7:E2:68:D3:1D:4A:FF:22:B1:74:9D:9E:AA:EC:8F:B7',
  // Upload key, CN=Verde Android Upload.
  '14:E5:CC:42:9C:07:C5:F4:F0:7C:50:0F:EE:19:DA:0C:F1:4E:CC:B4:55:E7:3F:95:FD:32:39:C0:AB:00:6D:38',
]

const json = (body: unknown) =>
  new Response(JSON.stringify(body), {
    headers: {
      'Content-Type': 'application/json',
      'Cache-Control': 'public, max-age=3600',
      'X-Content-Type-Options': 'nosniff',
    },
  })

export function wellKnown(path: string) {
  if (path === '/.well-known/assetlinks.json')
    return json([
      {
        relation: ['delegate_permission/common.handle_all_urls'],
        target: {
          namespace: 'android_app',
          package_name: androidPackage,
          sha256_cert_fingerprints: androidCertificates,
        },
      },
    ])
  if (path === '/.well-known/apple-app-site-association')
    return json({
      applinks: {
        // `components` is read by iOS 13 and later; `appID` and `paths` by older releases.
        details: [
          {
            appIDs: [iosAppId],
            components: [{ '/': openPaths, comment: 'Open a Verde Link in the app' }],
            appID: iosAppId,
            paths: [openPaths],
          },
        ],
      },
    })
  return null
}
