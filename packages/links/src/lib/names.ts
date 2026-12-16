// Name policy for <name>-<random>.verdeai.link links. Extend the lists here.

/**
 * Brands that phishing pages impersonate, matched anywhere in the name (hyphens removed, digit look-alikes folded).
 * Only distinctive names belong here; brands that are also ordinary words go in blockedBrandWords.
 */
export const blockedBrands = [
  // Payments, banks and finance
  'paypal', 'venmo', 'cashapp', 'zelle', 'revolut', 'klarna', 'mastercard', 'americanexpress', 'wellsfargo',
  'bankofamerica', 'citibank', 'hsbc', 'barclays', 'santander', 'lloyds', 'natwest', 'monzo', 'capitalone', 'usbank',
  'schwab', 'robinhood', 'hmrc',
  // Crypto
  'coinbase', 'binance', 'metamask', 'trezor', 'opensea', 'uniswap', 'bitcoin', 'ethereum',
  // Big tech, email and cloud
  'icloud', 'itunes', 'google', 'gmail', 'youtube', 'microsoft', 'office365', 'hotmail', 'onedrive', 'sharepoint',
  'amazon', 'yahoo', 'protonmail', 'dropbox', 'docusign', 'adobe', 'github', 'gitlab', 'cloudflare', 'openai',
  'chatgpt', 'anthropic',
  // Social and messaging
  'facebook', 'instagram', 'whatsapp', 'twitter', 'tiktok', 'snapchat', 'linkedin', 'discord', 'telegram', 'reddit',
  'pinterest',
  // Shopping, shipping, telecom and streaming
  'ebay', 'walmart', 'costco', 'bestbuy', 'shopify', 'etsy', 'alibaba', 'aliexpress', 'fedex', 'usps', 'royalmail',
  'netflix', 'spotify', 'disney', 'epicgames', 'roblox', 'verizon', 'tmobile', 'vodafone', 'xbox',
  // Verde itself
  'verdeai', 'openverde',
]

/**
 * Brands that are also ordinary words, matched as a whole hyphen-separated word (also with digit look-alikes), or
 * joined to a blocked term or "id" (for example "applelogin" or "appleid").
 */
export const blockedBrandWords = [
  'apple', 'meta', 'chase', 'citi', 'visa', 'amex', 'wise', 'stripe', 'fidelity', 'vanguard', 'kraken', 'ledger',
  'phantom', 'outlook', 'live', 'azure', 'windows', 'aws', 'aol', 'zoom', 'slack', 'claude', 'messenger', 'signal',
  'target', 'dhl', 'ups', 'steam', 'att', 'irs', 'bank',
]

/** Generic phishing terms, matched as whole words and as two joined words ("sign-in" reads as "signin"). */
export const blockedTerms = [
  'login', 'logon', 'signin', 'signon', 'sso', 'oauth', 'authenticate', 'verify', 'verification', 'validate',
  'confirm', 'account', 'accounts', 'secure', 'security', 'wallet', 'wallets', 'support', 'helpdesk', 'password',
  'passwd', 'recover', 'recovery', 'unlock', 'suspended', 'billing', 'invoice', 'payment', 'refund', 'banking',
  'mnemonic', 'seedphrase', 'airdrop', 'claim', 'giveaway', 'official', 'admin', 'webmail',
]

/** Labels that must never be issued or impersonated. */
export const reservedNames = [
  'www', 'api', 'admin', 'app', 'report', 'abuse', 'mail', 'status', 'static', 'assets', 'cdn', 'verde', 'help', 'docs',
  'security', 'open',
]

/** A trailing word like these makes a name read as a domain, e.g. "example-com". */
const domainWords = [
  'com', 'net', 'org', 'gov', 'edu', 'mil', 'int', 'io', 'co', 'info', 'biz', 'xyz', 'top', 'uk', 'us', 'eu', 'de',
  'fr', 'es', 'it', 'nl', 'ru', 'cn', 'jp', 'in', 'br', 'au', 'ca', 'tk', 'ml', 'ga', 'cf', 'gq', 'ly', 'me', 'cc',
]
const urlWords = ['www', 'http', 'https', 'html', 'php']

export const MAX_NAME = 40

const brandSet = new Set(blockedBrands)
const brandWordSet = new Set(blockedBrandWords)
const termSet = new Set(blockedTerms)

/** Lowercase ASCII words joined by single hyphens; accents are folded, everything else becomes a separator. */
export function normalizeName(raw: string) {
  const words = raw
    .normalize('NFKD')
    .replace(/[̀-ͯ]/g, '')
    .toLowerCase()
    .replace(/['\u2019]/g, '') // "Jonathan's" reads as jonathans, not jonathan-s
    .replace(/[^a-z0-9]+/g, '-')
    .split('-')
    .filter(Boolean)
  let name = ''
  for (const word of words) {
    const next = name ? `${name}-${word}` : word
    if (next.length > MAX_NAME) {
      if (!name) name = word.slice(0, MAX_NAME)
      break
    }
    name = next
  }
  return name
}

const leet = (s: string, one: string) =>
  s.replace(/0/g, 'o').replace(/1/g, one).replace(/3/g, 'e').replace(/4/g, 'a').replace(/5/g, 's').replace(/7/g, 't').replace(/8/g, 'b').replace(/vv/g, 'w').replace(/rn/g, 'm')
const forms = (s: string) => new Set([s, leet(s, 'l'), leet(s, 'i')])

function brandIn(text: string) {
  for (const form of forms(text)) for (const brand of brandSet) if (form.includes(brand)) return brand
  return ''
}

function brandWord(word: string) {
  for (const form of forms(word))
    for (const brand of brandWordSet) {
      if (form === brand) return brand
      if (!form.startsWith(brand) && !form.endsWith(brand)) continue
      const rest = form.startsWith(brand) ? form.slice(brand.length) : form.slice(0, -brand.length)
      if (rest === 'id' || termSet.has(rest)) return brand
    }
  return ''
}

const term = (word: string) => [...forms(word)].find((form) => termSet.has(form)) ?? ''

/** Why a normalized name may not be used, or '' when it is allowed. */
export function nameProblem(name: string) {
  const words = name.split('-')
  if (reservedNames.includes(name) || words[0] === 'www') return `"${name}" is reserved.`
  const brand = brandIn(words.join(''))
  if (brand) return `Names can't contain "${brand}".`
  for (const [i, word] of words.entries()) {
    const found = brandWord(word) || term(word) || (i + 1 < words.length ? term(word + words[i + 1]) : '')
    if (found) return `Names can't contain "${found}".`
    if (urlWords.includes(word)) return `Names can't look like a web address.`
  }
  if (words.length > 1 && domainWords.includes(words[words.length - 1]))
    return `Names can't look like a domain such as "${words.slice(-2).join('.')}".`
  return ''
}

/** Explicit names: normalized, and refused with a reason when they break the policy. */
export function explicitName(raw: string): { name: string } | { problem: string } {
  const name = normalizeName(raw)
  if (!raw.trim()) return { name: '' }
  if (!name) return { problem: 'Names need at least one letter or number.' }
  const problem = nameProblem(name)
  return problem ? { problem } : { name }
}

/** Automatic names (title or folder): blocked words are dropped, and a name that still fails is not used. */
export function automaticName(raw: string) {
  const stem = raw.replace(/\.[a-z0-9]{1,5}$/i, '')
  const words: string[] = []
  const all = normalizeName(stem).split('-').filter(Boolean)
  for (let i = 0; i < all.length; i++) {
    if (i + 1 < all.length && term(all[i] + all[i + 1])) i++
    else if (!brandIn(all[i]) && !brandWord(all[i]) && !term(all[i]) && !urlWords.includes(all[i])) words.push(all[i])
  }
  while (words.length > 1 && domainWords.includes(words[words.length - 1])) words.pop()
  const name = normalizeName(words.join('-'))
  return name && !nameProblem(name) ? name : ''
}
