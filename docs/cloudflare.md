# Cloudflare setup (one time, ~5 minutes)

pop-in uses one wildcard route, so you never touch Cloudflare again when you add apps.

1. **Add your domain to Cloudflare** (nameservers pointed at Cloudflare).
2. **Create a tunnel:** Zero Trust → Networks → Tunnels → Create → *Cloudflared*.
   Copy the token from the install command and put it in `CF_TUNNEL_TOKEN`.
3. **Add a public hostname** on that tunnel:
   - Subdomain: `*`  · Domain: `your-domain`
   - Service: `HTTP` → `localhost:80`
4. **DNS:** the dashboard doesn't always create a wildcard record. If `*.your-domain`
   is missing, add a `CNAME` named `*` pointing to `<tunnel-id>.cfargotunnel.com`, proxied (orange cloud).

`tunnel/setup.sh` probes a random subdomain afterwards. A 404 from nginx means the wildcard works.

## Protecting private apps

Anything under `*.your-domain` is public. For admin pages (monitor, dashboards),
add a Cloudflare Access application (Zero Trust → Access → Applications → Self-hosted)
for `monitor.your-domain` with an email-OTP policy containing only your address.

## Protecting the dashboard

`pop-in panel on` puts the dashboard at `panel.your-domain` behind a password. To add Cloudflare's own
login in front of it:

1. In Zero Trust → **Access → Applications**, add a *Self-hosted* application for `panel.your-domain`
   with an **Allow** policy for your email address.
2. Open the application's settings and copy its **Application Audience (AUD) tag**. Your team name is
   the `<team>` in `<team>.cloudflareaccess.com` (Zero Trust → Settings → Custom pages).
3. Put both in `/etc/pop-in/pop-in.conf` and turn the panel on again:

   ```bash
   PANEL_ACCESS_TEAM=yourteam
   PANEL_ACCESS_AUD=4714c1358e65fe4b408ad6d432a5f878f08194bdb4752441fd56faefa9b2b6f2
   ```

   ```bash
   sudo pop-in panel on
   ```

pop-in then checks Cloudflare's signed token on every request, so the dashboard can't be reached
without both your Cloudflare login and the password.

## Why no port forwarding

cloudflared makes an outbound connection to Cloudflare, so the box works behind
CGNAT, hostel/university Wi-Fi, or a router you can't configure. Your home IP is
never published.
