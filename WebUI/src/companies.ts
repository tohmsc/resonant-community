// A company's logo, from the email domain of the people you meet.
//
// Logo order (see <CompanyMark>):
//   1. The official glyph from Simple Icons (CC0) when the company is a brand we
//      know, by its domain or a subdomain of it, or a brand in brands.ts whose
//      website matches (zoom.us → Zoom).
//   2. The icon the company publishes on its own website (Swift fetches it from
//      the site itself and caches it).
//   3. A neutral lettered tile.

import type { SimpleIcon } from "simple-icons";
import {
  siAirbnb, siAirtable, siApple, siAtlassian, siAudi, siAuth0, siBinance, siBitbucket, siBmw, siBookingdotcom, siBosch,
  siCalendly, siClerk, siClickup, siCloudflare, siCoinbase, siConfluence, siDatabricks, siDatadog, siDeepl, siDell,
  siDeutschetelekom, siDigitalocean, siDoordash, siDropbox, siDuolingo, siElastic, siExpedia, siFigma, siFramer, siGithub,
  siGitlab, siGoogle, siGrafana, siHetzner, siHp, siHubspot, siHuggingface, siIntel, siIntercom, siJetbrains, siKlarna,
  siLinear, siLoom, siLoops, siLufthansa, siLyft, siMailchimp, siMeta, siMiro, siMistralai, siMongodb, siN26, siN8n,
  siNetflix, siNetlify, siNotion, siNvidia, siOkta, siPagerduty, siPaypal, siPerplexity, siPinterest, siPorsche,
  siPosthog, siRailway, siRaycast, siRender, siResend, siRetool, siRevolut, siSamsung, siSap, siSentry, siShopify,
  siSiemens, siSnapchat, siSnowflake, siSony, siSpotify, siStripe, siSupabase, siTesla, siTiktok, siTrello,
  siUber, siVercel, siVodafone, siVolkswagen, siWebflow, siWise, siYoutube, siZalando, siZapier, siAnthropic,
  siCursor, siAsana, siTodoist, siJira, siReddit, siDiscord,
} from "simple-icons";

const GLYPHS: Record<string, SimpleIcon> = {
  "airbnb.com": siAirbnb, "airtable.com": siAirtable, "apple.com": siApple, "atlassian.com": siAtlassian, "audi.com": siAudi, "audi.de": siAudi,
  "auth0.com": siAuth0, "binance.com": siBinance, "bitbucket.org": siBitbucket, "bmw.com": siBmw, "bmw.de": siBmw, "bmwgroup.com": siBmw,
  "booking.com": siBookingdotcom, "bosch.com": siBosch, "de.bosch.com": siBosch, "calendly.com": siCalendly, "clerk.com": siClerk, "clerk.dev": siClerk,
  "clickup.com": siClickup, "cloudflare.com": siCloudflare, "coinbase.com": siCoinbase, "databricks.com": siDatabricks, "datadoghq.com": siDatadog,
  "deepl.com": siDeepl, "dell.com": siDell, "telekom.de": siDeutschetelekom, "telekom.com": siDeutschetelekom, "digitalocean.com": siDigitalocean,
  "doordash.com": siDoordash, "dropbox.com": siDropbox, "duolingo.com": siDuolingo, "elastic.co": siElastic, "expedia.com": siExpedia,
  "figma.com": siFigma, "framer.com": siFramer, "github.com": siGithub, "gitlab.com": siGitlab, "google.com": siGoogle, "grafana.com": siGrafana,
  "hetzner.com": siHetzner, "hp.com": siHp, "hubspot.com": siHubspot, "huggingface.co": siHuggingface, "intel.com": siIntel, "intercom.io": siIntercom,
  "intercom.com": siIntercom, "jetbrains.com": siJetbrains, "klarna.com": siKlarna, "linear.app": siLinear, "loom.com": siLoom, "loops.so": siLoops,
  "lufthansa.com": siLufthansa, "lyft.com": siLyft, "mailchimp.com": siMailchimp, "meta.com": siMeta, "fb.com": siMeta, "miro.com": siMiro,
  "mistral.ai": siMistralai, "mongodb.com": siMongodb, "n26.com": siN26, "n8n.io": siN8n, "netflix.com": siNetflix, "netlify.com": siNetlify,
  "notion.so": siNotion, "makenotion.com": siNotion, "nvidia.com": siNvidia, "okta.com": siOkta, "pagerduty.com": siPagerduty, "paypal.com": siPaypal,
  "perplexity.ai": siPerplexity, "pinterest.com": siPinterest, "porsche.com": siPorsche, "porsche.de": siPorsche, "posthog.com": siPosthog,
  "railway.app": siRailway, "railway.com": siRailway, "raycast.com": siRaycast, "render.com": siRender, "resend.com": siResend, "retool.com": siRetool,
  "revolut.com": siRevolut, "samsung.com": siSamsung, "sap.com": siSap, "sentry.io": siSentry, "shopify.com": siShopify, "siemens.com": siSiemens,
  "snap.com": siSnapchat,
  "snowflake.com": siSnowflake, "sony.com": siSony, "spotify.com": siSpotify, "stripe.com": siStripe, "supabase.com": siSupabase, "supabase.io": siSupabase,
  "tesla.com": siTesla, "tiktok.com": siTiktok, "bytedance.com": siTiktok, "trello.com": siTrello, "uber.com": siUber, "vercel.com": siVercel,
  "vodafone.com": siVodafone, "vodafone.de": siVodafone, "volkswagen.de": siVolkswagen, "volkswagen.com": siVolkswagen, "webflow.com": siWebflow,
  "wise.com": siWise, "youtube.com": siYoutube, "zalando.de": siZalando, "zalando.com": siZalando, "zapier.com": siZapier,
  "anthropic.com": siAnthropic, "cursor.com": siCursor, "anysphere.co": siCursor, "asana.com": siAsana, "todoist.com": siTodoist, "doist.com": siTodoist,
  "reddit.com": siReddit, "redditinc.com": siReddit, "discord.com": siDiscord, "jira.com": siJira, "confluence.com": siConfluence,
};

/** The official glyph for a company domain or any subdomain of it (eng.stripe.com → Stripe). */
export function companyGlyph(domain: string): SimpleIcon | undefined {
  const parts = domain.toLowerCase().split(".");
  for (let i = 0; i < parts.length - 1; i++) {
    const hit = GLYPHS[parts.slice(i).join(".")];
    if (hit) return hit;
  }
  return undefined;
}
