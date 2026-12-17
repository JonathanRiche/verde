import { createFileRoute } from '@tanstack/solid-router'

import { SITE_ORIGIN } from '../lib/seo'

const title = 'Privacy Policy — Verde'
const description = 'How Verde handles Android app data, paired hosts, voice, notifications, and deletion requests.'

export const Route = createFileRoute('/privacy')({
  head: () => ({
    meta: [
      { title },
      { name: 'description', content: description },
      { property: 'og:title', content: title },
      { property: 'og:description', content: description },
      { property: 'og:url', content: `${SITE_ORIGIN}/privacy` },
    ],
    links: [{ rel: 'canonical', href: `${SITE_ORIGIN}/privacy` }],
  }),
  component: Privacy,
})

function Privacy() {
  return (
    <main class="wrap privacy-page">
      <article class="term-card privacy-policy">
        <p class="tag">Verde · Privacy</p>
        <h1 class="heading">Privacy policy</h1>
        <p class="privacy-date">Updated December 17, 2026</p>
        <p>This policy describes how Riche Works handles information in the Verde Android companion app (package <code>dev.verdeai.app</code>), its connections to paired Verde hosts, and this website. For privacy questions, contact <a href="mailto:privacy@verdeai.dev">privacy@verdeai.dev</a>. You can also <a href="#data-deletion">request data deletion</a>.</p>

        <h2>Your phone, your host, your providers</h2>
        <p>The Android app pairs with a Verde host you choose. Coding agents, workspace files, and terminals run on that host. The app sends your requests to the host and displays the host’s responses. If you start a live voice session, the app also connects directly to your host’s configured voice provider.</p>
        <p>Pairing authorizes your device to access a host. This Android app does not create Verde Cloud accounts or provision cloud workspaces. A host can be on your own computer or infrastructure operated by someone else. If you use a hosted machine, VPN, proxy, or tunnel, the operators process connection information and may process connection contents if they operate the host or terminate the connection.</p>

        <h2>Information used to provide the app</h2>
        <ul>
          <li><strong>Pairing and access:</strong> host addresses and names, pairing information, device identifiers and labels, device credentials, access permissions, and trusted TLS key information are used to connect your device, authenticate requests, and control access.</li>
          <li><strong>Chats and agent work:</strong> prompts, replies, conversation titles and transcripts, drafts, selected models and providers, approvals, and task status are handled to run and display your conversations.</li>
          <li><strong>Files and images:</strong> images you select or capture and submit, workspace file paths and contents you open or reference, code, and diffs are handled to attach context, preview files, and perform requested work. Content can contain personal or confidential information you include.</li>
          <li><strong>Terminal and repository operations:</strong> commands, terminal input and output, repository metadata, commit messages, and requested changes are sent to or received from the host. Commands and agent tools can access files and contact other services with the permissions available on that host; repository pushes send data to the configured Git remote.</li>
          <li><strong>Connection and local state:</strong> network status, synchronization cursors, cached views, preferences, and error information support reconnection, restoring the interface, and troubleshooting. Hosts and network services can observe IP addresses and request timing.</li>
        </ul>

        <h2>Who receives information</h2>
        <p>Your paired host processes and can retain the content and operations you send. People with access to the same workspace or thread may be able to read your messages, attachments, and results, depending on permissions granted by the host operator. The host’s configured AI providers receive prompts, relevant conversation history, attachments, code, and tool results needed for the selected agent. Tools and integrations may send information to additional destinations when you use them. Host operators, AI providers, Git hosting services, and other services you choose have their own privacy, retention, and account settings, including any model-training settings.</p>
        <p>Verde does not sell your personal information or use your chat content for advertising. Google receives technical data from the optional features described below.</p>

        <h2>Voice and microphone</h2>
        <p>If you use dictation, Android’s speech recognition service converts your speech to text. Depending on your device and speech service, recognition may use an online service. When you send the recognized text in Verde, it becomes a message to your paired host.</p>
        <p>If you start a live voice session, the app sends microphone audio directly over an encrypted connection to the voice provider configured on your host, such as OpenAI Realtime or Google Gemini Live. The provider processes the audio and returns responses and captions. Verde can save the session transcript to the companion chat on your host. The voice provider’s settings and policies govern its retention and use of audio and related data.</p>

        <h2>Reporting an AI reply</h2>
        <p>On Android and iOS, Settings lets you send a short excerpt or a description of an AI text or voice reply to Riche Works. You review the text before sending. Leave out credentials and private workspace details. The app does not automatically attach conversation history, audio, account details, a device ID or host information. Riche Works and its email service process the report to investigate issues and improve safety. Cloudflare handles delivery and uses your IP address for rate limiting. We keep a random report reference, content hash and delivery status to avoid duplicate sends, and schedule those records for deletion after 30 days. To request deletion of a report held by Riche Works, use the process below.</p>

        <h2>Install script</h2>
        <p>When you download <code>verdeai.dev/install.sh</code>, the website counts the request with the approximate country, region and city Cloudflare derives from your IP address, and the kind of client (for example curl). To estimate unique devices, it stores a hash of your IP address and user agent keyed by a random value that changes every day and is deleted after the day ends, so the hash cannot be reversed or linked across days. It does not store your IP address or user agent.</p>
        <p>After a successful install, the script sends one anonymous message with a random install ID saved in <code>~/.config/verde/install-id</code>, your operating system, CPU architecture, the Verde version, and whether it was a new install, update or reinstall. Set <code>VERDE_NO_TELEMETRY=1</code> or <code>DO_NOT_TRACK=1</code> to skip it. We use these counts only to understand how many people install Verde and on which platforms.</p>

        <h2>Optional notifications</h2>
        <p>If you enable notifications, Firebase Cloud Messaging (FCM) uses a Firebase installation ID and a delivery token to route notifications to your app installation. The Verde push relay stores the delivery token and a record needed to route and revoke that registration. The relay and FCM carry encrypted notification payloads. The relay does not decrypt or retain notification content. Turning off notifications asks the app to remove its push registration and revoke the relay registration. Firebase’s own data is subject to <a href="https://firebase.google.com/support/privacy">Firebase’s privacy and retention practices</a>.</p>

        <h2>Camera, selected media, and device authentication</h2>
        <p>Camera permission enables pairing QR-code scanning and taking photos for attachments. You can pair manually without scanning. Android’s photo and file pickers let you choose attachment images without granting broad access to your photo library. Photos submitted in a chat are sent to your paired host and can be passed to the selected AI provider.</p>
        <p>QR scanning uses Google ML Kit. Google states that scan images and recognition results are processed on-device and are not sent to its servers by ML Kit. The SDK sends technical data to Google, including device and app information, per-installation identifiers, performance metrics, API configuration, input/output sizes, feature versions, events, and error codes. Google uses these for diagnostics, usage analytics, maintenance, and abuse prevention. See <a href="https://developers.google.com/ml-kit/terms">ML Kit privacy information</a>, <a href="https://developers.google.com/ml-kit/android-data-disclosure">its Android data disclosures</a>, and <a href="https://policies.google.com/privacy">Google’s Privacy Policy</a>.</p>
        <p>Optional app lock uses Android’s biometric or device-credential prompt. Verde receives the authentication outcome, not your fingerprint, face template, or screen-lock secret. Internet and network-state access enable host communication and reconnection. You can manage camera permission and app data in Android Settings.</p>

        <h2>Storage and retention</h2>
        <p>The phone stores pairing credentials and local app records, including cached views and drafts, using app-private storage. Credential and view-cache stores are encrypted with keys protected by Android Keystore. The app disables Android cloud backup. Temporary camera captures use the app’s private cache; file previews also use temporary in-memory storage. Session access tokens are kept in memory.</p>
        <p>Local pairing and cached records remain until you remove them, the app replaces them, or you clear app storage. Push relay registrations remain until revoked or removed when the provider reports an invalid token. Host and provider retention depends on their settings and policies. When you contact support, Riche Works and its email provider receive your address and the message. Support correspondence is retained as needed to resolve and follow up on the request.</p>

        <h2 id="data-deletion">Request data deletion</h2>
        <p>To request deletion of Android app data held by Riche Works, including reply reports, related support correspondence or Verde push relay records, <a href="mailto:privacy@verdeai.dev?subject=Verde%20Android%20data%20deletion%20request">email a Verde Android data deletion request</a>. Describe the data you want deleted and give enough context for us to locate it. We may ask for information to verify the request. Keep passwords, pairing codes, and private workspace content out of your message.</p>
        <ul>
          <li><strong>On your phone:</strong> sign out or remove the host in Verde to clear its local credentials and associated cached data. To remove remaining app-local data, clear Verde’s storage in Android Settings or uninstall the app. Delete separate exports or copies where you saved them.</li>
          <li><strong>On your host:</strong> use its deletion controls or contact the host operator to remove chats, files, logs, or backups and revoke device access. Removing Verde from your phone does not delete host records.</li>
          <li><strong>At other providers:</strong> use the provider’s own controls or contact it directly to delete records it holds, such as AI conversation data or Git history.</li>
        </ul>

        <h2>Security</h2>
        <p>Android host connections use encrypted HTTPS/WSS transport and pin the host’s TLS public key during pairing. The app blocks cleartext host traffic. Verify that you trust the host before pairing or accepting a changed key, protect your phone and host, and revoke lost devices. Encryption in transit does not prevent the destination host or selected provider from processing the content, and no storage or transmission method can guarantee absolute security.</p>

        <h2>This website</h2>
        <p>The Verde website is served through Cloudflare. Requests expose information such as your IP address, browser/request details, requested URL, and timing to the hosting service for delivery, security, and operational logging. If you choose a theme, a <code>verde_theme</code> cookie remembers that preference; you can clear it in your browser. Website operational records follow the hosting service’s configuration and retention practices. See <a href="https://www.cloudflare.com/privacypolicy/">Cloudflare’s Privacy Policy</a>. The site also loads fonts from Google Fonts, which receives your IP address and browser request information when those fonts are fetched. See <a href="https://developers.google.com/fonts/faq/privacy">Google Fonts privacy information</a>. Following an external link subjects your visit to that destination’s policies.</p>

        <h2>Changes and contact</h2>
        <p>We will update this page and its effective date when these practices change. For questions about this policy or access, correction, or deletion requests concerning information held by the Verde developer, email <a href="mailto:privacy@verdeai.dev">privacy@verdeai.dev</a>.</p>
        <p class="privacy-back"><a href="/">Back to Verde</a></p>
      </article>
    </main>
  )
}
