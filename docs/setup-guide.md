# yammr setup guide: Globus sign-in, an AWS front end, and Kimi-K3 on AMD GPUs

This guide takes you from nothing to a working service where people at your institution sign in
with Globus, get a personal API token, and use it to talk to a Kimi-K3 model running on your own
8-GPU AMD machine.

It is written for someone who has used a Linux command line but has not set up a web service,
single sign-on, or a model server before. Every step says which machine to type on, gives the
command, and tells you what you should see.

**How much of this has been tested.** yammr itself was built and exercised on a laptop while
writing this guide (start-up, the redirect to Globus, API tokens, relaying and streaming to a
stand-in model server, shutdown). Nothing here has yet been run on the real AWS host, the real GPU
node, or with a real Globus login. Each section carries one of two labels:

- **Status: tested on a laptop build** — the yammr behaviour described was observed.
- **Status: not yet run** — written from documentation and source code; expect to adjust details.

[Section 16](#16-validation-checklist) collects the not-yet-run steps into a checklist.

## Contents

1. [What you are building](#1-what-you-are-building)
2. [Background: how the pieces work](#2-background-how-the-pieces-work)
3. [Before you start](#3-before-you-start)
4. [Set up the AWS host](#4-set-up-the-aws-host)
5. [Register yammr with Globus](#5-register-yammr-with-globus)
6. [Install Erlang and build yammr](#6-install-erlang-and-build-yammr)
7. [Configure yammr](#7-configure-yammr)
8. [Run yammr as a service](#8-run-yammr-as-a-service)
9. [HTTPS with nginx and certbot](#9-https-with-nginx-and-certbot)
10. [GPU node: serve Kimi-K3 with vLLM](#10-gpu-node-serve-kimi-k3-with-vllm)
11. [Connect the two with a reverse SSH tunnel](#11-connect-the-two-with-a-reverse-ssh-tunnel)
12. [First sign-in and first request](#12-first-sign-in-and-first-request)
13. [Operating the service](#13-operating-the-service)
14. [Troubleshooting](#14-troubleshooting)
15. [Security checklist and known limitations](#15-security-checklist-and-known-limitations)
16. [Validation checklist](#16-validation-checklist)
17. [References](#17-references)
18. [Appendix A: try sign-in on your laptop first](#18-appendix-a-try-sign-in-on-your-laptop-first)
19. [Appendix B: what changes on newer yammr branches](#19-appendix-b-what-changes-on-newer-yammr-branches)

---

## 1. What you are building

![Overall architecture: users reach nginx on the AWS host, which passes requests to yammr; yammr checks sign-in with Globus and forwards model requests through an SSH tunnel to vLLM on the GPU node](diagrams/architecture.svg)

There are three machines:

| Label used in this guide | What it is | What runs there |
|---|---|---|
| **[laptop]** | Your own computer | A browser and a terminal |
| **[AWS host]** | A small Amazon EC2 virtual machine running Amazon Linux 2023, reachable from the internet | nginx, yammr |
| **[GPU node]** | Your in-house server with 8 AMD Instinct MI355X GPUs, not reachable from the internet | vLLM serving Kimi-K3, and the tunnel client |

**Why split it this way?** The GPU node stays behind your site firewall with no ports opened. The
AWS host is the only machine exposed to the internet, and it holds no model and no GPUs. The GPU
node connects *outward* to the AWS host and keeps that connection open; requests travel back down
it.

### Words used in this guide

| Term | Meaning |
|---|---|
| **LLM gateway** | A program that sits between users and a model server. It decides who may use the model and passes their requests on. yammr is one. |
| **OpenAI-compatible API** | A widely copied way of talking to a model over HTTP (for example `POST /v1/chat/completions`). Most tools can use any server that speaks it. vLLM and yammr both do. |
| **OIDC (OpenID Connect)** | A standard that lets one website ("sign in with ...") rely on another service to check who a person is. |
| **Identity provider (IdP)** | The service that checks who you are. Here it is Globus Auth, which in turn sends you to your institution's login page. |
| **Client ID and client secret** | A username and password for *yammr itself*, issued by Globus when you register the application. The secret must be kept private. |
| **Redirect URI** | The exact web address Globus sends the browser back to after login. Globus refuses any address you have not registered. Also called a callback URL. |
| **Scope** | A named piece of information the application asks for at sign-in, such as `email`. |
| **API token** | A long random string (starts with `yk_`) that a program sends with each request to prove which user it acts for. yammr issues these. |
| **TLS / HTTPS** | Encryption for web traffic. Needs a certificate, which you get free from Let's Encrypt. |
| **Reverse proxy** | A web server that accepts connections from the internet and passes them to another program on the same machine. nginx plays this role. |
| **Reverse SSH tunnel** | An SSH connection opened *from* a protected machine *to* a public one, which the public machine can then use to reach back in. |
| **ROCm** | AMD's GPU software stack (the counterpart of NVIDIA's CUDA). |
| **vLLM** | An open-source model server that loads a model onto GPUs and offers an OpenAI-compatible API. |
| **systemd** | The Linux component that starts programs at boot and restarts them if they stop. A program it manages is called a *service* and is described by a *unit file*. |
| **Security group** | AWS's firewall around a virtual machine. |

### Placeholders

Replace these wherever they appear:

| Placeholder | Replace with |
|---|---|
| `yammr.example.org` | The public DNS name you choose for the service |
| `you@example.org` | Your email address |
| `AWS_PUBLIC_IP` | The Elastic IP address of the AWS host |
| `YOUR_CLIENT_ID`, `YOUR_CLIENT_SECRET` | The values Globus gives you in [section 5](#5-register-yammr-with-globus) |
| `UPSTREAM_API_KEY` | A random key you generate in [section 10](#10-gpu-node-serve-kimi-k3-with-vllm) |
| `YAMMR_REPO_URL` | The Git address of the yammr copy that contains this guide |

---

## 2. Background: how the pieces work

You can skip this section and come back to it when something does not behave as expected.

### What yammr does and does not do

yammr has two jobs.

1. **A small website.** People sign in, press a button to generate an API token, and see example
   commands for using it.
2. **A relay.** Programs send requests to `/v1/...` with their API token. yammr checks the token,
   replaces it with the model server's own key, and passes the request to the model server.

It is early-stage software (its own README calls it "prototype-level code"). In the version this
guide uses it has one model server behind it, no usage limits, no usage accounting, and no
administrator screen. The usage numbers on the dashboard are placeholders. [Section
15](#15-security-checklist-and-known-limitations) lists what that means for you.

### How sign-in works

![Sign-in sequence between the browser, yammr, and Globus Auth](diagrams/oidc-signin.svg)

The important points:

- yammr never sees anyone's password. The browser is sent to Globus, which sends it on to the
  institution's own login page.
- Globus will only send the browser back to a **redirect URI** you registered in advance. For
  this deployment that is `https://yammr.example.org/yammr/auth/callback`. It must match exactly:
  same `https`, same name, same path, no extra `/` at the end.
- In step 7 yammr proves to Globus that it is the registered application by sending the **client
  secret**. That happens directly between the AWS host and Globus, never through the browser.
- Globus insists that redirect URIs use HTTPS (the only exception is `http://localhost`, for
  testing). This is why the AWS host needs a real DNS name and a certificate.

After sign-in, the browser holds a session cookie valid for 8 hours. Sessions are kept in memory,
so restarting yammr signs everyone out of the website. API tokens are stored on disk and keep
working.

### How an API request travels

![Path of one API request from the client through nginx, yammr, and the SSH tunnel to vLLM, and back](diagrams/request-flow.svg)

Two different secrets are involved, and they are easy to confuse:

| Secret | Who holds it | Who checks it |
|---|---|---|
| The user's yammr token (`yk_...`) | Each user | yammr |
| The upstream key (`UPSTREAM_API_KEY`) | yammr's config file, and vLLM | vLLM |

Users never see the upstream key. If someone leaves, you revoke their yammr token; the upstream
key does not change.

### Why the tunnel is opened from the GPU node

Site firewalls normally block connections coming *in* but allow connections going *out*. So the
GPU node opens an SSH connection to the AWS host and asks it: "listen on your port 30000, and send
anything that arrives there down this connection to my port 8000." yammr then talks to
`127.0.0.1:30000` on the AWS host as if the model server were local. Nothing has to change on your
site firewall, and the model server is never exposed to the internet.

---

## 3. Before you start

You need:

- [ ] An **AWS account** in which you can create an EC2 instance, a security group, and an
      Elastic IP.
- [ ] A **DNS name you control**, where you can add an `A` record (for example
      `yammr.your-institution.edu`).
- [ ] A **Globus account** linked to your institution, to register the application. If you have
      registered an application before, you can reuse the same Globus *project*.
- [ ] **Administrator (sudo) access on the GPU node**, or a cluster administrator who will run the
      steps in sections 10 and 11 with you. The node needs Docker, the AMD GPU driver, and about
      2 TB of free fast disk.
- [ ] **Outbound SSH (port 22) allowed** from the GPU node to the internet. Test it later in
      [section 11](#11-connect-the-two-with-a-reverse-ssh-tunnel).
- [ ] A copy of **yammr that includes this guide**. The guide depends on a few changes that are
      not in the original project's `main` branch (see [section
      6](#6-install-erlang-and-build-yammr)).

**Time.** Allow two to three hours for the AWS host and yammr. The model download is about
1.56 TB: roughly 3.5 hours on a 1 Gbit/s link, a day and a half on 100 Mbit/s. Start it early
([section 10](#10-gpu-node-serve-kimi-k3-with-vllm), "Download the model") and do the AWS work
while it runs.

**A suggested order.** Sections 4 to 9 give you a working website with sign-in, without any model
behind it. Sections 10 and 11 add the model. You can stop and check at the end of each.

---

## 4. Set up the AWS host

**Status: not yet run.** These are standard AWS console steps.

### Launch the instance

In the AWS console, go to **EC2 → Instances → Launch instances** and choose:

| Setting | Value | Why |
|---|---|---|
| Name | `yammr` | |
| AMI | Amazon Linux 2023, 64-bit (x86) | What this guide is written for |
| Instance type | `t3.medium` (2 vCPU, 4 GB) | Building Erlang needs the memory; yammr itself is light |
| Key pair | Create or pick one, and keep the `.pem` file | This is how you log in |
| Storage | 30 GB gp3 | Room for the Erlang build |

### Security group

Under **Network settings**, create a security group with exactly these inbound rules:

| Type | Port | Source | Purpose |
|---|---|---|---|
| SSH | 22 | Your own IP address | You, administering the machine |
| SSH | 22 | The GPU node's public IP address | The tunnel (add this in [section 11](#11-connect-the-two-with-a-reverse-ssh-tunnel)) |
| HTTP | 80 | 0.0.0.0/0 | Certificate checks, and redirecting to HTTPS |
| HTTPS | 443 | 0.0.0.0/0 | The service |

> **Do not open port 4434.** yammr listens on it without encryption, on every network interface.
> Only nginx, on the same machine, should reach it. The security group is what keeps it private.

### A fixed address and a DNS name

1. **EC2 → Elastic IPs → Allocate Elastic IP address**, then **Actions → Associate** and pick the
   `yammr` instance. This is `AWS_PUBLIC_IP`. Without it the address changes when the instance
   stops.
2. With whoever runs your DNS, add:

   ```
   Type:  A
   Name:  yammr            (so the full name is yammr.example.org)
   Value: AWS_PUBLIC_IP
   TTL:   300
   ```

3. **[laptop]** Check that the name resolves, then log in:

   ```bash
   dig +short yammr.example.org
   ssh -i your-key.pem ec2-user@yammr.example.org
   ```

   You should see `AWS_PUBLIC_IP` from `dig`, and a shell prompt like
   `[ec2-user@ip-172-31-30-191 ~]$` from `ssh`. DNS changes can take a few minutes to appear.

4. **[AWS host]** Bring the system up to date:

   ```bash
   sudo dnf upgrade -y
   ```

---

## 5. Register yammr with Globus

**Status: not yet run.** The page names below follow Globus's current developer guide. If the
screens look different, the fields to look for are the same.

You are creating an *application registration*: a record at Globus that says "an application
called yammr exists, it lives at this address, and here is its password."

1. **[laptop]** Open <https://app.globus.org/settings/developers> and sign in.
2. Choose the option for registering a **portal or science gateway** (an application you host
   that people sign in to through a browser).
3. Select an existing **project** or create one. A project is just a folder for registrations,
   with a contact email. If you have a project from another service, using it again is fine.
4. Fill in the form:

   | Field | Value |
   |---|---|
   | App Name | `yammr` (users see this on the Globus consent page) |
   | Redirects | `https://yammr.example.org/yammr/auth/callback` |
   | Required Identity | Your institution (for example "Massachusetts Institute of Technology") |
   | Pre-select Identity Provider | The same institution |
   | Native App | Leave unticked |

   If you plan to try [Appendix A](#18-appendix-a-try-sign-in-on-your-laptop-first), add a second
   redirect on its own line: `http://localhost:4434/yammr/auth/callback`.

5. Press **Register App**. You land on the application's page, which shows a **Client UUID**.
   That is `YOUR_CLIENT_ID`. The page should also show **App Type: Confidential Client**.
6. Press **Add Client Secret**, give it a description such as `aws host`, and copy the secret
   **now**. It is shown once. That is `YOUR_CLIENT_SECRET`.

Keep both values somewhere safe (a password manager) until [section 7](#7-configure-yammr).

### Things to get right

- **The redirect must match exactly.** yammr's callback path is `/yammr/auth/callback`, with no
  `/` at the end. `https://yammr.example.org/yammr/auth/callback/` will not work, and neither will
  `http://`.
- **"Required Identity" is your only access control.** yammr gives an API token to anyone Globus
  lets through. Setting Required Identity to your institution means a person must have an identity
  from that institution linked to their Globus account. If you leave it empty, anyone with any
  Globus login can use your GPUs.
- **The secret is a password.** Do not put it in email, chat, or Git. If it leaks, add a new
  secret, update yammr, then delete the old one.

### Globus facts yammr relies on

You do not type these anywhere except the issuer; they are here for reference and troubleshooting.
They come from Globus's published configuration document at
<https://auth.globus.org/.well-known/openid-configuration>.

| Item | Value |
|---|---|
| Issuer | `https://auth.globus.org` (no `/` at the end) |
| Authorization endpoint | `https://auth.globus.org/v2/oauth2/authorize` |
| Token endpoint | `https://auth.globus.org/v2/oauth2/token` |
| Signing keys | `https://auth.globus.org/jwk.json` |
| Scopes Globus lists | `openid`, `email`, `profile` |
| Claims yammr reads | `email` (identifies the user) and `name` (shown on the dashboard) |

yammr only needs the issuer. At start-up it fetches the configuration document and finds the rest
itself.

---

## 6. Install Erlang and build yammr

**Status: build tested on a laptop** (macOS, Erlang/OTP 29, rebar3 3.28). **The Amazon Linux
commands are not yet run.**

yammr is written in Erlang. Amazon Linux 2023 does not package a new enough version (yammr needs
Erlang/OTP 27 or later; the add-on repository has 26), so you build Erlang from source. This is
a one-time step of about 15 to 30 minutes. The finished yammr build carries its own copy of the
Erlang runtime, so Erlang is only needed for building.

All commands in this section are on the **[AWS host]**.

### Build tools and Erlang

```bash
sudo dnf install -y git gcc gcc-c++ make perl autoconf tar gzip ncurses-devel openssl-devel

cd ~
curl -LO https://github.com/erlang/otp/releases/download/OTP-29.1.3/otp_src_29.1.3.tar.gz
tar -zxf otp_src_29.1.3.tar.gz
cd otp_src_29.1.3
./configure --without-javac --without-wx --without-odbc
make -j"$(nproc)"
sudo make install
```

`openssl-devel` matters: without it Erlang is built with no encryption support and yammr cannot
talk to Globus. Check both the version and the encryption library:

```bash
erl -noshell -eval 'io:format("OTP ~s, ~p~n", [erlang:system_info(otp_release), crypto:info_lib()]), halt().'
```

You should see `OTP 29` followed by a line mentioning `OpenSSL`. An error about `crypto` means
`openssl-devel` was missing when you ran `./configure`; install it and repeat from `./configure`.

### rebar3, the Erlang build tool

```bash
cd ~
curl -LO https://s3.amazonaws.com/rebar3/rebar3
chmod +x rebar3
sudo mv rebar3 /usr/local/bin/
rebar3 --version
```

You should see `rebar 3.28` or later.

### Get yammr

```bash
cd ~
git clone YAMMR_REPO_URL yammr
cd yammr
git checkout globus-setup-guide
git log -1 --oneline
```

> **Which copy of yammr?** This guide needs changes that are on the `globus-setup-guide` branch
> and not (yet) in the original project. They make the sign-in cookie survive the trip to Globus
> and back, let you choose which scopes are requested, let yammr run behind nginx, and make it
> shut down cleanly. `YAMMR_REPO_URL` is wherever that branch has been published, for example
> your fork on GitHub. If it has not been published yet, copy it from the laptop that has it:
>
> ```bash
> # [laptop]
> rsync -a --exclude _build path/to/yammr/ ec2-user@yammr.example.org:yammr/
> ```

### Build and install

```bash
cd ~/yammr
rebar3 as prod release
```

The first run downloads yammr's libraries and prints many compiler warnings from them; those are
harmless. You should see, at the end:

```
===> Release successfully assembled: _build/prod/rel/yammr
```

Install it under `/opt/yammr`, owned by root so the running service cannot alter its own program:

```bash
sudo mkdir -p /opt/yammr
sudo cp -a _build/prod/rel/yammr/. /opt/yammr/
sudo chown -R root:root /opt/yammr
ls /opt/yammr
```

You should see `bin`, `erts-...`, `lib`, and `releases`.

### Make sign-in problems visible in the log

As shipped, yammr only logs warnings and errors, and it reports failed sign-ins at a lower level
("notice"), so they are silently dropped. Lower the threshold:

```bash
sudo sed -i 's/logger_level, warning/logger_level, notice/' /opt/yammr/releases/0.9.0/sys.config
cat /opt/yammr/releases/0.9.0/sys.config
```

You should see `[{kernel, [{logger_level, notice}]}].`

---

## 7. Configure yammr

**Status: tested on a laptop build** (the configuration keys and their effects). **The Amazon
Linux commands are not yet run.**

All commands are on the **[AWS host]**.

### A dedicated user and directories

Running yammr as its own unprivileged user limits the damage if something goes wrong.

```bash
sudo useradd --system --home-dir /var/lib/yammr --shell /sbin/nologin yammr
sudo install -d -o yammr -g yammr -m 750 /var/lib/yammr
sudo install -d -o yammr -g yammr -m 750 /etc/yammr
```

- `/etc/yammr` holds the configuration file.
- `/var/lib/yammr` holds the token store.

### The configuration file

Start from the example that comes with this guide:

```bash
sudo install -o yammr -g yammr -m 600 ~/yammr/docs/examples/config.globus.toml.example /etc/yammr/config.toml
sudo nano /etc/yammr/config.toml
```

Mode `600` means only the `yammr` user can read it. That matters because the Globus client secret
and the upstream key are written in this file in plain text.

Edit it to look like this, with your own values:

```toml
[server]
port = 4434
db_path = "/var/lib/yammr/user_tokens.dets"
public_url = "https://yammr.example.org"

[upstream]
host = "127.0.0.1"
port = 30000
api_token = "UPSTREAM_API_KEY"
model = "kimi-k3"
response_timeout_ms = 300000

[oidc]
issuer = "https://auth.globus.org"
client_redirect_uri = "https://yammr.example.org/yammr/auth/callback"
client_id = "YOUR_CLIENT_ID"
client_secret = "YOUR_CLIENT_SECRET"
scopes = ["openid", "profile", "email"]
```

You do not have `UPSTREAM_API_KEY` yet. Leave the placeholder; you fill it in during
[section 11](#11-connect-the-two-with-a-reverse-ssh-tunnel). yammr starts and sign-in works
without it.

> **Do not use `priv/yammr-sample.toml`.** That file in the yammr source describes settings the
> program does not read. `config.toml.example` and the file above are the correct ones.

### Every setting explained

| Setting | Required | Meaning |
|---|---|---|
| `[server] port` | yes | The port yammr listens on, unencrypted. nginx forwards to it. |
| `[server] db_path` | yes | File where API token fingerprints are stored. yammr creates it. |
| `[server] public_url` | no | The address users type. Needed behind nginx so that the dashboard shows `https://` addresses and the session cookie is marked secure. |
| `[server] cert_path`, `key_path`, `tls_port` | no | Make yammr serve HTTPS itself. Not used here, because nginx does that. |
| `[upstream] host`, `port` | yes | Where the model server is. Here, the AWS end of the tunnel. yammr speaks plain HTTP to it. |
| `[upstream] api_token` | yes | The key yammr presents to the model server. Must equal vLLM's `--api-key`. |
| `[upstream] model` | no | Model name shown in the dashboard's example commands. Must equal vLLM's `--served-model-name`. |
| `[upstream] response_timeout_ms` | no | How long to wait for the model server, in milliseconds. Without it, yammr gives up after 5 seconds if no answer has started, which is too short for a large model. |
| `[oidc] issuer` | yes | The identity provider. yammr contacts it at start-up. |
| `[oidc] client_redirect_uri` | yes | Must equal a redirect registered at Globus, character for character. |
| `[oidc] client_id`, `client_secret` | yes | From Globus. |
| `[oidc] scopes` | no | What to ask Globus for. Without it yammr also asks for `offline_access`, which Globus does not list. |

yammr finds this file through the environment variable `YAMMR_CONFIG_PATH`; if that is not set
it looks in `/etc/yammr/config.toml`, which is where you just put it.

---

## 8. Run yammr as a service

**Status: tested on a laptop build** (start, stop, and failure behaviour of the release). **The
systemd unit is not yet run.**

All commands are on the **[AWS host]**.

Install the unit file and start the service:

```bash
sudo cp ~/yammr/docs/examples/yammr.service /etc/systemd/system/yammr.service
sudo systemctl daemon-reload
sudo systemctl enable --now yammr
sudo systemctl status yammr --no-pager
```

You should see `Active: active (running)`. `enable` makes it start at boot; `--now` also starts
it immediately.

Check that it answers locally:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:4434/
curl -s http://127.0.0.1:4434/v1/models
```

You should see `200`, then:

```json
{"error":{"message":"Invalid token","type":"Unauthorized"}}
```

That error is correct: you asked for the model list without a token.

Look at the log:

```bash
sudo journalctl -u yammr -n 30 --no-pager
```

One warning is expected and harmless:

```
yammr: TLS listener disabled, missing [server] keys: [cert_path,key_path,tls_port]; serving plain HTTP only
```

If the service is not running, the log will show an Erlang "crash report". These are long, but
the cause is usually in the first few lines. See [section 14](#14-troubleshooting).

What the unit file does, briefly:

- runs `/opt/yammr/bin/yammr foreground` as the `yammr` user;
- sets `HOME=/var/lib/yammr`, where the Erlang runtime keeps a small cookie file;
- sets `ERL_EPMD_ADDRESS=127.0.0.1` so Erlang's own management ports listen on this machine only;
- restarts yammr five seconds after a crash.

---

## 9. HTTPS with nginx and certbot

**Status: not yet run.**

All commands are on the **[AWS host]**.

nginx receives connections from the internet on ports 80 and 443 and passes them to yammr. certbot
obtains a free certificate from Let's Encrypt and renews it automatically.

### Install and configure nginx

```bash
sudo dnf install -y nginx certbot python3-certbot-nginx
sudo cp ~/yammr/docs/examples/nginx-yammr.conf /etc/nginx/conf.d/yammr.conf
sudo sed -i 's/yammr.example.org/YOUR.REAL.NAME/' /etc/nginx/conf.d/yammr.conf
sudo nginx -t
sudo systemctl enable --now nginx
```

Replace `YOUR.REAL.NAME` with your DNS name before running the `sed` line. `nginx -t` should end
with `test is successful`.

The file you copied only handles plain HTTP. That is deliberate: certbot edits it to add HTTPS.
If you add certificate lines by hand first, nginx refuses to start because the certificate does
not exist yet.

**[laptop]** Check that plain HTTP reaches yammr through nginx:

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://yammr.example.org/
```

You should see `200`.

### Get the certificate

```bash
sudo certbot --nginx -d yammr.example.org -m you@example.org --agree-tos --redirect
```

certbot proves to Let's Encrypt that you control the name (which is why port 80 must be open to
the world), installs the certificate, and rewrites the nginx file so that port 80 redirects to
443. You should see `Successfully deployed certificate`.

Turn on automatic renewal and test it:

```bash
sudo systemctl enable --now certbot-renew.timer
sudo certbot renew --dry-run
```

**[laptop]** Check HTTPS:

```bash
curl -s -o /dev/null -w '%{http_code}\n' https://yammr.example.org/
curl -sI http://yammr.example.org/ | head -3
```

You should see `200`, then a `301` redirect whose `Location` starts with `https://`.

Open `https://yammr.example.org/` in a browser. You should see yammr's sign-in page with a
padlock in the address bar.

### Why the nginx file has these lines

| Line | Reason |
|---|---|
| `proxy_buffering off` | Model answers are streamed word by word. With buffering on, nginx would hold them and deliver everything at the end. |
| `proxy_read_timeout 600s` | nginx otherwise drops a connection that is silent for 60 seconds. A large model can take longer to begin. |
| `client_max_body_size 8m` | yammr reads each request in one piece of at most 8 MB. This makes nginx give a clear "too large" error instead. |
| `proxy_set_header Host $host` | Passes the public name through. |

### Try sign-in now

You have everything needed for sign-in, even with no model connected. Press **Continue with
single sign-on** on the sign-in page. You should be taken to Globus, then your institution's
login, then back to a yammr dashboard showing your name. If not, see
[section 14](#14-troubleshooting), and consider
[Appendix A](#18-appendix-a-try-sign-in-on-your-laptop-first) to narrow it down.

> **This is the step most likely to need attention.** A real Globus login has not yet been tried
> with yammr. One specific concern is noted in [section 14](#14-troubleshooting) under "Token
> exchange failed".

---

## 10. GPU node: serve Kimi-K3 with vLLM

**Status: not yet run.** The commands come from the vLLM recipe for this exact model and
hardware, and from AMD's documentation, as read on 7 December 2026. GPU software moves quickly:
before you start, open the recipe page and compare.

- vLLM recipe for Kimi-K3 on MI355X: <https://recipes.vllm.ai/moonshotai/Kimi-K3?hardware=mi355x>
- Model page: <https://huggingface.co/moonshotai/Kimi-K3>

All commands are on the **[GPU node]**. They assume Ubuntu 24.04, which AMD supports for these
GPUs. (Amazon Linux is not on AMD's supported list, which is one more reason the GPU node and the
AWS host are different machines.)

### What you are about to run

| Item | Detail |
|---|---|
| Model | `moonshotai/Kimi-K3`, open weights, no sign-up needed to download |
| Size | 2.8 trillion parameters, already compressed to 4 bits per weight by its makers; about **1.56 TB** to download |
| Kind | "Mixture of experts": only a fraction of the model is used for each word, which is why something this large is practical |
| Inputs | Text and images |
| Context | Up to 1,048,576 tokens |
| Licence | "Kimi K3 License": free to use, with conditions for very large commercial services. Read it: <https://huggingface.co/moonshotai/Kimi-K3/blob/main/LICENSE> |
| Hardware the recipe asks for | At least 8 MI355X (or MI350X) GPUs |
| Model server | vLLM 0.29 or later, in AMD's ROCm container image |

Your 8 GPUs have 288 GB each, 2,304 GB in total, against about 1,561 GB of weights. The rest is
working memory for conversations. (That sum is ours; neither the model's makers nor the recipe
publish a memory figure.)

### Step 1: check the GPUs and driver

```bash
lsmod | grep amdgpu
sudo dkms status
```

You should see lines containing `amdgpu`, and from `dkms` something like
`amdgpu/..., <kernel version>, x86_64: installed`.

If you have AMD's tools on the host, list the GPUs:

```bash
amd-smi list
```

You should see eight devices. If `amd-smi` is not found, that is fine; step 3 runs it inside a
container instead.

**If the driver is missing**, install it following AMD's instructions for your system:
<https://instinct.docs.amd.com/projects/amdgpu-docs/en/latest/>. On Ubuntu 24.04 the outline is
below. Check the version number in the repository address against AMD's page first; a reboot is
needed afterwards.

```bash
sudo apt install "linux-headers-$(uname -r)" "linux-modules-extra-$(uname -r)"

sudo mkdir --parents --mode=0755 /etc/apt/keyrings
wget https://repo.radeon.com/rocm/rocm.gpg.key -O - | gpg --dearmor | sudo tee /etc/apt/keyrings/rocm.gpg > /dev/null
echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/rocm.gpg] https://repo.radeon.com/amdgpu/31.70/ubuntu noble main" | sudo tee /etc/apt/sources.list.d/amdgpu.list
sudo apt update
sudo apt install amdgpu-dkms
sudo usermod -a -G render,video "$LOGNAME"
sudo reboot
```

You only need the *driver* on the host. The rest of ROCm comes inside the container.

> **On a shared cluster**, do not install drivers yourself. Ask the administrators which node to
> use, whether Docker is available (some clusters offer Podman or Apptainer instead), and whether
> the node is reserved for you. The commands below assume Docker and that you may use all 8 GPUs.
> If your cluster uses Slurm and Apptainer, skip to
> [the Slurm alternative](#alternative-a-slurm-cluster-with-apptainer) at the end of this section.

### Step 2: check Docker

```bash
docker --version
docker run --rm hello-world
```

You need Docker 23 or later. If `docker run` reports "permission denied", either prefix the
commands with `sudo` or have yourself added to the `docker` group.

### Step 3: check that a container can see the GPUs

```bash
docker run --rm --device /dev/kfd --device /dev/dri --group-add video \
    rocm/dev-ubuntu-24.04 amd-smi list
```

You should see all eight GPUs listed. `/dev/kfd` and `/dev/dri` are how the AMD driver presents
GPUs to programs; passing them with `--device` is what gives the container access.

### Step 4: choose where the model lives

The download is 1.56 TB, and loading is much faster from local NVMe storage than from a network
file system.

```bash
df -h /data
sudo mkdir -p /data/huggingface
sudo chown "$USER" /data/huggingface
```

Use whatever large local disk you have in place of `/data`. You want at least 2 TB free.

### Step 5: download the model

This takes hours. Run it inside `tmux` so that it keeps going if your connection to the node
drops.

```bash
tmux new -s download

python3 -m venv ~/hf-venv
~/hf-venv/bin/pip install -U huggingface_hub
HF_HOME=/data/huggingface ~/hf-venv/bin/hf download moonshotai/Kimi-K3
```

Press `Ctrl-b` then `d` to leave it running; `tmux attach -t download` returns to it. If the
download is interrupted, run the same `hf download` command again and it resumes.

When it finishes you should see a path ending in `snapshots/<long id>`, and:

```bash
du -sh /data/huggingface
```

should report about 1.5 T.

### Step 6: create the upstream key

This is the secret shared between yammr and vLLM (`UPSTREAM_API_KEY`).

```bash
openssl rand -hex 32
```

Copy the output. Then create the settings file for the service:

```bash
sudo install -m 600 ~/yammr/docs/examples/vllm-kimi.env.example /etc/vllm-kimi.env
sudo nano /etc/vllm-kimi.env
```

(If the yammr source is not on the GPU node, copy the two `vllm-kimi` files from
`docs/examples/` across first.) Set:

```
VLLM_API_KEY=<the key you just generated>
HF_CACHE=/data/huggingface
VLLM_IMAGE=vllm/vllm-openai-rocm:nightly-rocm100
```

> **Which image tag?** The recipe names `vllm/vllm-openai-rocm:nightly-rocm100`. When this guide
> was written, nightly builds had moved on to a `nightly-rocm101` tag and the last numbered
> release was `v0.34.0`; it was not clear from the documentation which of those serve this model
> correctly on MI355X. Use whatever the recipe page says on the day. Do not use the
> `:kimi-k3` tag: the recipe says it predates fixes this model needs.

### Step 7: first start, by hand

Start it once in the foreground so you can watch it load. This is the recipe's command with three
changes: the port is published on `127.0.0.1` only, and `--api-key` and `--served-model-name` are
added.

```bash
source <(sudo cat /etc/vllm-kimi.env)

docker run --rm --name vllm-kimi \
    --device=/dev/kfd --device=/dev/dri \
    --security-opt seccomp=unconfined --group-add video \
    --privileged --ipc=host \
    -p 127.0.0.1:8000:8000 \
    -v "$HF_CACHE":/root/.cache/huggingface \
    -e VLLM_ROCM_USE_AITER=1 \
    -e SAFETENSORS_FAST_GPU=1 \
    -e VLLM_ROCM_USE_AITER_MOE_SITUV2=1 \
    -e VLLM_USE_BREAKABLE_CUDAGRAPH=0 \
    -e VLLM_ROCM_AITER_MLA_ASM_PADDING=asm \
    -e VLLM_ROCM_AITER_MLA_DCP_VERIFY=asm \
    -e AITER_FLYDSL_STAGE2_FP8=1 \
    -e VLLM_USE_RUST_FRONTEND=1 \
    "$VLLM_IMAGE" moonshotai/Kimi-K3 \
    --api-key "$VLLM_API_KEY" \
    --served-model-name kimi-k3 \
    --trust-remote-code \
    --tensor-parallel-size 8 \
    --load-format auto \
    --mm-encoder-tp-mode data \
    --max-num-seqs 128 \
    --max-num-batched-tokens 4096 \
    --compilation-config '{"cudagraph_mode":"FULL_DECODE_ONLY","custom_ops":["+fused_rms_norm_gated"]}' \
    --gpu-memory-utilization 0.9 \
    --max-model-len 1048576 \
    --enable-prefix-caching \
    --kv-cache-dtype fp8 \
    --attention-config '{"mla_prefill_backend":"ROCM_AITER_FA"}' \
    --stream-interval 10 \
    --enable-auto-tool-choice \
    --tool-call-parser kimi_k3 \
    --reasoning-parser kimi_k3
```

Loading takes a long time. It is ready when the output shows a line like
`Application startup complete`. In another terminal you can watch the GPUs fill up:

```bash
docker exec vllm-kimi amd-smi monitor
```

The flags you are most likely to care about:

| Flag | Meaning |
|---|---|
| `-p 127.0.0.1:8000:8000` | Offer the server on this machine only. Without `127.0.0.1:` it would be open to your whole network. |
| `--api-key` | Requests must carry this key. yammr supplies it. |
| `--served-model-name kimi-k3` | The short name clients use for the model. |
| `--tensor-parallel-size 8` | Spread the model across all 8 GPUs. |
| `--max-model-len 1048576` | Longest conversation accepted, in tokens. |
| `--max-num-seqs 128` | How many requests are worked on at once. |
| `--gpu-memory-utilization 0.9` | Use up to 90% of each GPU's memory. |
| `--trust-remote-code` | Allows code shipped with the model to run. The model needs it. |
| `--tool-call-parser`, `--reasoning-parser` | Let clients use tool calling, and separate the model's "thinking" from its answer. |

The remaining flags and the `-e` settings are AMD-specific performance settings from the recipe.
Leave them as the recipe gives them. The recipe also uses `--privileged`, which gives the
container wide access to the machine; vLLM's general AMD instructions do not use it, so once
everything works you may want to try without.

### Step 8: test it locally

In another terminal on the **[GPU node]**:

```bash
source <(sudo cat /etc/vllm-kimi.env)

curl -s http://127.0.0.1:8000/v1/models -H "Authorization: Bearer $VLLM_API_KEY"

curl -s http://127.0.0.1:8000/v1/chat/completions \
    -H "Authorization: Bearer $VLLM_API_KEY" \
    -H "Content-Type: application/json" \
    -d '{"model": "kimi-k3", "messages": [{"role": "user", "content": "Say hello in five words."}]}'
```

The first should list a model with `"id": "kimi-k3"`. The second should return JSON containing
the model's reply. Without the `Authorization` header you should get a `401` error, which shows
the key is being enforced.

### Step 9: run it as a service

Stop the foreground run with `Ctrl-c`, then:

```bash
sudo cp ~/yammr/docs/examples/vllm-kimi.service /etc/systemd/system/vllm-kimi.service
sudo systemctl daemon-reload
sudo systemctl enable --now vllm-kimi
sudo journalctl -u vllm-kimi -f
```

Watch until `Application startup complete` appears again, press `Ctrl-c` to stop watching (the
service keeps running), and repeat the tests from step 8.

### Alternative: a Slurm cluster with Apptainer

**Status: supplied by a site that runs this model on this hardware under Slurm; not run by the
authors of this guide.** Site-specific names have been replaced with generic ones.

On a shared research cluster you usually cannot run Docker or install a systemd service. Instead
you submit a *batch job* to the scheduler (Slurm), and the job runs the model server from an
Apptainer image (a container stored as a single `.sif` file). This replaces steps 2, 3, 6, 7 and
9 above. You still need the model downloaded (step 5) to a shared directory.

The job script is `docs/examples/vllm-kimi.sbatch`.

**What to change for your site** (all near the top of the file):

| Line | Generic value in the file | Set it to |
|---|---|---|
| `#SBATCH --partition` | `gpu-partition` | The Slurm partition that contains the MI355X node |
| `#SBATCH --nodelist` | `gpu-node-01` | The node's name |
| `#SBATCH --time` | `24:00:00` | The longest run your site allows |
| `#SBATCH --output`, `--error` | `vllm-logs/vllm-%j.out` | Where the job's log goes; `%j` becomes the job number |
| `SCRATCH_DIR` | `/scratch/${USER}` | Fast local disk on the GPU node, with room for the 1.56 TB model |
| `SIF_SRC` | `${HOME}/containers/rocm-vllm-latest.sif` | The container image on shared storage |
| `MODEL_SRC` | `/shared/models/Kimi-K3` | The downloaded model on shared storage (the directory containing `config.json`) |
| `SERVED_MODEL` | `kimi-k3` | Leave as is, so it matches `[upstream] model` in yammr's config |

**Get the container image.** If your site does not already provide one, build it from the same
image as the Docker route (see "Which image tag?" in step 6), on a machine with Apptainer:

```bash
mkdir -p ~/containers
apptainer pull ~/containers/rocm-vllm-latest.sif docker://vllm/vllm-openai-rocm:nightly-rocm100
```

**Submit the job** from a login node:

```bash
mkdir -p vllm-logs
sbatch docs/examples/vllm-kimi.sbatch
squeue -u "$USER"
```

`sbatch` prints `Submitted batch job <number>`. `squeue` shows it as `R` (running) once the node
is free. Then watch the log:

```bash
tail -f vllm-logs/vllm-<number>.out vllm-logs/vllm-<number>.err
```

The first lines of the `.out` file are the connection details:

```
========================================
api_key=<a random key>
model=kimi-k3
base_url=http://gpu-node-01.your.site:8000/v1
========================================
```

That `api_key` is `UPSTREAM_API_KEY`. The server is ready when `Application startup complete`
appears. Test it from the login node, using the values from the banner:

```bash
curl -s http://gpu-node-01.your.site:8000/v1/models -H "Authorization: Bearer <api_key>"
```

**What the script does, in order:**

1. Generates a fresh API key and prints the banner.
2. Copies the container image and, if it is not already there, the model from shared storage to
   local disk on the node. Loading from local disk is much faster. The first run copies 1.56 TB
   and takes a long time; later runs skip it.
3. Creates cache directories on local disk. The AMD libraries compile GPU code the first time
   they run and store it there, so later starts are quicker. The container image itself is
   read-only, which is why one of these directories is mounted over a path inside it.
4. Starts `vllm serve` inside the container.

**How it differs from the Docker route above:**

| Difference | Effect |
|---|---|
| `--language-model-only` | Text only. Requests containing images are not supported with this script. |
| `--load-format runai_streamer` with `--model-loader-extra-config` | A faster, parallel way of reading the weights from disk |
| `VLLM_ENGINE_READY_TIMEOUT_S=7200` | Allows up to two hours for the model to load before vLLM gives up |
| `--host 0.0.0.0` | The server listens on the node's network address, not only on `127.0.0.1`, so other machines inside the cluster can reach it. The API key is what protects it. |
| A new API key every job | You must copy the new key into yammr's config each time the job restarts, unless you fix the key as described below |
| A time limit | When the job reaches its limit the model server stops, and yammr answers `502` until you submit the job again |

> **One change from the script as supplied.** The original copied prebuilt GPU code out of the
> local container image *before* copying that image into place, which would fail the first time
> the job runs on a node. Here the image is copied first. Nothing else in the logic was changed.

**Keeping the same key between jobs.** To avoid editing yammr's config after every restart, keep
the key in a private file and have the script read it. Create the file once:

```bash
openssl rand -base64 32 > ~/.vllm-kimi-key
chmod 600 ~/.vllm-kimi-key
```

Then, in the script, replace the line that starts `VLLM_API_KEY=` with:

```bash
VLLM_API_KEY="$(cat "${HOME}/.vllm-kimi-key")"
```

and delete the `api_key=` line from the banner so the key is not written to the log.

**If the path inside the container changes.** Two lines in the script mention `python3.14`. That
is the Python version inside the container image. If a newer image uses a different version, the
job fails with a "no such file or directory" error for that path; update the number in both
places.

**The tunnel on a cluster.** In [section 11](#11-connect-the-two-with-a-reverse-ssh-tunnel) the
tunnel client runs on the same machine as the model server. On a cluster it normally runs
somewhere that stays up between jobs and can reach the GPU node, such as a service or login
node; ask your administrators where long-running connections are permitted. Two things change:

- In the `ssh`/`autossh` command and in `yammr-tunnel.service`, the forwarding option becomes
  `-R 127.0.0.1:30000:gpu-node-01.your.site:8000` (the node's name in place of the second
  `127.0.0.1`).
- If you cannot install a systemd service there, run the `autossh` command from step 5 inside
  `tmux`, or as a user-level service with `systemctl --user`.

---

## 11. Connect the two with a reverse SSH tunnel

**Status: not yet run.**

The GPU node will log in to the AWS host as a special user that can do exactly one thing: ask the
AWS host to listen on its own port 30000 and send the traffic back down the connection.

If the model runs as a Slurm job, read "The tunnel on a cluster" at the end of
[section 10](#alternative-a-slurm-cluster-with-apptainer) first.

### Step 1: a restricted account on the AWS host

**[AWS host]**

```bash
sudo useradd --create-home --shell /sbin/nologin yammr-tunnel
sudo install -d -o yammr-tunnel -g yammr-tunnel -m 700 /home/yammr-tunnel/.ssh

sudo tee /etc/ssh/sshd_config.d/60-yammr-tunnel.conf > /dev/null <<'EOF'
Match User yammr-tunnel
    AllowTcpForwarding remote
    PermitListen 127.0.0.1:30000
    GatewayPorts no
    X11Forwarding no
    AllowAgentForwarding no
    PermitTTY no
    ForceCommand /sbin/nologin
EOF

sudo sshd -t && sudo systemctl reload sshd
```

`sshd -t` checks the file for mistakes and prints nothing if it is correct. What the settings
mean: this user may only create a listening port on the AWS host (`remote`), only port 30000 on
`127.0.0.1`, and gets no shell and no terminal.

### Step 2: a key on the GPU node

**[GPU node]**

```bash
sudo useradd --system --create-home --shell /usr/sbin/nologin yammr-tunnel
sudo -u yammr-tunnel mkdir -m 700 /home/yammr-tunnel/.ssh
sudo -u yammr-tunnel ssh-keygen -t ed25519 -N '' -C yammr-tunnel@gpu-node -f /home/yammr-tunnel/.ssh/id_ed25519
sudo cat /home/yammr-tunnel/.ssh/id_ed25519.pub
```

The last command prints one line starting with `ssh-ed25519`. That is the *public* key; it is
safe to copy. The private key stays on the GPU node.

Also find the address the GPU node appears to come from on the internet:

```bash
curl -s https://checkip.amazonaws.com
```

### Step 3: allow the key and the address

**[AWS host]** Paste the public key line in place of the placeholder:

```bash
echo 'ssh-ed25519 AAAA...the-whole-line... yammr-tunnel@gpu-node' | sudo tee /home/yammr-tunnel/.ssh/authorized_keys
sudo chown yammr-tunnel:yammr-tunnel /home/yammr-tunnel/.ssh/authorized_keys
sudo chmod 600 /home/yammr-tunnel/.ssh/authorized_keys
```

**AWS console:** in the instance's security group, add an inbound rule: **SSH, port 22, source =
the address from step 2** followed by `/32`. If your site sends traffic out through several
addresses, ask your network team for the range.

### Step 4: try the tunnel by hand

**[GPU node]**

```bash
sudo -u yammr-tunnel ssh -N \
    -o StrictHostKeyChecking=accept-new \
    -o ExitOnForwardFailure=yes \
    -i /home/yammr-tunnel/.ssh/id_ed25519 \
    -R 127.0.0.1:30000:127.0.0.1:8000 \
    yammr-tunnel@yammr.example.org
```

It should print a line about adding the host to the list of known hosts, then sit silently. That
silence is success: the tunnel is up. `accept-new` records the AWS host's identity the first time,
so that later connections can detect an impostor.

Reading `-R 127.0.0.1:30000:127.0.0.1:8000`: "on the remote side (the AWS host), listen on
`127.0.0.1:30000`; send what arrives to `127.0.0.1:8000` on this side (vLLM)."

**[AWS host]** While it is running, test from the other end, using the upstream key:

```bash
curl -s http://127.0.0.1:30000/v1/models -H "Authorization: Bearer UPSTREAM_API_KEY"
```

You should see the same model list you saw on the GPU node. Then stop the tunnel on the GPU node
with `Ctrl-c`.

### Step 5: keep the tunnel up permanently

`autossh` restarts SSH when the connection drops, and systemd restarts `autossh`.

**[GPU node]**

```bash
sudo apt install -y autossh
sudo cp ~/yammr/docs/examples/yammr-tunnel.service /etc/systemd/system/yammr-tunnel.service
sudo sed -i 's/yammr.example.org/YOUR.REAL.NAME/' /etc/systemd/system/yammr-tunnel.service
sudo systemctl daemon-reload
sudo systemctl enable --now yammr-tunnel
sudo systemctl status yammr-tunnel --no-pager
```

You should see `Active: active (running)`. Repeat the `curl` test from step 4 on the AWS host.

If `autossh` cannot be installed, replace `/usr/bin/autossh -M 0` with `/usr/bin/ssh` in the unit
file and delete the `AUTOSSH_GATETIME` line. With `Restart=always`, systemd alone does nearly as
well.

The unit sends a keep-alive every 30 seconds and gives up after three are missed, so a dead
connection is noticed in about 90 seconds and re-made 10 seconds later.

### Step 6: give yammr the upstream key

**[AWS host]**

```bash
sudo nano /etc/yammr/config.toml      # set api_token = "<the upstream key>"
sudo systemctl restart yammr
sudo systemctl status yammr --no-pager
```

Restarting signs everyone out of the website; API tokens keep working.

---

## 12. First sign-in and first request

**Status: the yammr side was tested on a laptop build against a stand-in model server. Not yet
run end to end.**

### Get a token

1. **[laptop]** Open `https://yammr.example.org/` and press **Continue with single sign-on**.
2. Log in through Globus and your institution, and accept the consent page.
3. On the dashboard, generate an API token. It starts with `yk_` and is shown **once**; copy it
   now. yammr keeps only a fingerprint of it and cannot show it again. Each person has one token
   at a time; generating another replaces it.

The dashboard's "Connect" card shows ready-made commands with your address and model name filled
in.

### Use it

**[laptop]**

```bash
export YAMMR_API_KEY="yk_...paste yours..."

curl https://yammr.example.org/v1/models \
    -H "Authorization: Bearer $YAMMR_API_KEY"

curl https://yammr.example.org/v1/chat/completions \
    -H "Authorization: Bearer $YAMMR_API_KEY" \
    -H "Content-Type: application/json" \
    -d '{"model": "kimi-k3", "messages": [{"role": "user", "content": "Say hello in five words."}]}'
```

You should see the model list, then a reply.

To watch the answer arrive piece by piece, add `"stream": true` and `-N`:

```bash
curl -N https://yammr.example.org/v1/chat/completions \
    -H "Authorization: Bearer $YAMMR_API_KEY" \
    -H "Content-Type: application/json" \
    -d '{"model": "kimi-k3", "stream": true, "messages": [{"role": "user", "content": "Count to ten slowly."}]}'
```

You should see a series of `data: {...}` lines appearing one after another, ending with
`data: [DONE]`. If they all appear at once at the end, see "streaming" in
[section 14](#14-troubleshooting).

From Python, with the `openai` package (`pip install openai`):

```python
import os
from openai import OpenAI

client = OpenAI(
    base_url="https://yammr.example.org/v1",
    api_key=os.environ["YAMMR_API_KEY"],
)

reply = client.chat.completions.create(
    model="kimi-k3",
    messages=[{"role": "user", "content": "Say hello in five words."}],
)
print(reply.choices[0].message.content)
```

Any tool that accepts an "OpenAI-compatible base URL" can be pointed at
`https://yammr.example.org/v1` in the same way.

### What yammr lets through

Only these four requests are relayed. Anything else under `/v1/` gets `403 forbidden`.

| Method | Path |
|---|---|
| GET | `/v1/models` |
| POST | `/v1/chat/completions` |
| POST | `/v1/completions` |
| POST | `/v1/embeddings` |

Two things to know about Kimi-K3 through this route, from the vLLM recipe:

- The model always "thinks" before answering. In a multi-turn conversation, a program should send
  back the assistant's previous message in full, including its `reasoning_content` and any
  `tool_calls`.
- A request, including any images in it, must fit in 8 MB.

---

## 13. Operating the service

**Status: yammr commands tested on a laptop build; the rest not yet run.**

### Everyday commands

| Task | Machine | Command |
|---|---|---|
| Is yammr running? | AWS host | `sudo systemctl status yammr` |
| yammr's log, live | AWS host | `sudo journalctl -u yammr -f` |
| Restart yammr | AWS host | `sudo systemctl restart yammr` |
| nginx's logs | AWS host | `sudo tail -f /var/log/nginx/access.log /var/log/nginx/error.log` |
| Is the tunnel up? | AWS host | `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:30000/v1/models` (expect `401`: reachable, no key given) |
| Tunnel status | GPU node | `sudo systemctl status yammr-tunnel` |
| Model server log | GPU node | `sudo journalctl -u vllm-kimi -f` |
| GPU use | GPU node | `docker exec vllm-kimi amd-smi monitor` |
| Certificate dates | AWS host | `sudo certbot certificates` |

yammr has no request log of its own. nginx's access log is the record of who connected and when,
by IP address.

### Revoke one person's token

There is no administrator screen. A user can revoke their own token from the dashboard. To do it
for them, on the **[AWS host]**:

```bash
sudo -u yammr env HOME=/var/lib/yammr ERL_EPMD_ADDRESS=127.0.0.1 \
    /opt/yammr/bin/yammr eval 'yammr_tokens:revoke(<<"person@example.org">>).'
```

You should see `ok`. The address is the email Globus reported for that person. Note that they can
sign in again and generate a new token unless they are also blocked at the Globus or institution
level.

### Back up

The only state worth keeping is the token store and the configuration.

```bash
sudo tar -czf ~/yammr-backup-$(date +%F).tar.gz /etc/yammr /var/lib/yammr/user_tokens.dets
```

Treat the backup as a secret: it contains the Globus client secret and the upstream key. If the
token store is lost, nothing breaks; users simply generate new tokens.

### Upgrade yammr

```bash
cd ~/yammr
git pull
rebar3 as prod release
sudo systemctl stop yammr
sudo rm -rf /opt/yammr
sudo mkdir -p /opt/yammr
sudo cp -a _build/prod/rel/yammr/. /opt/yammr/
sudo chown -R root:root /opt/yammr
sudo sed -i 's/logger_level, warning/logger_level, notice/' /opt/yammr/releases/*/sys.config
sudo systemctl start yammr
```

Read [Appendix B](#19-appendix-b-what-changes-on-newer-yammr-branches) before moving to a newer
branch: some setting names change.

### Change a secret

| Secret | How |
|---|---|
| Globus client secret | At Globus, **Add Client Secret**; put the new value in `/etc/yammr/config.toml`; `sudo systemctl restart yammr`; test sign-in; then delete the old secret at Globus. |
| Upstream key | Generate a new one; set it in `/etc/vllm-kimi.env` on the GPU node and `sudo systemctl restart vllm-kimi` (the model reloads, which takes a while); set it in `/etc/yammr/config.toml` on the AWS host and restart yammr. |
| Tunnel key | Generate a new key pair on the GPU node, replace the line in `authorized_keys` on the AWS host, `sudo systemctl restart yammr-tunnel`. |

---

## 14. Troubleshooting

Start by finding out *which link is broken*. Work from the model outward:

| # | Test | Machine | Good result |
|---|---|---|---|
| 1 | `curl -s http://127.0.0.1:8000/v1/models -H "Authorization: Bearer KEY"` | GPU node | model list |
| 2 | `curl -s http://127.0.0.1:30000/v1/models -H "Authorization: Bearer KEY"` | AWS host | model list |
| 3 | `curl -s http://127.0.0.1:4434/v1/models -H "Authorization: Bearer yk_..."` | AWS host | model list |
| 4 | `curl -s https://yammr.example.org/v1/models -H "Authorization: Bearer yk_..."` | laptop | model list |

The first test that fails tells you where to look: 1 is vLLM, 2 is the tunnel, 3 is yammr, 4 is
nginx, DNS, or the security group.

### yammr will not start

Look at `sudo journalctl -u yammr -n 80 --no-pager`. Erlang crash reports are long; search for
these phrases.

| You see | Cause | Fix |
|---|---|---|
| `{badmatch,{error,enoent}}` and `yammr_config,load_and_parse` | The configuration file is missing | Check `/etc/yammr/config.toml` exists |
| `{badmatch,{error,eacces}}` and `yammr_config` | The `yammr` user cannot read the file | `sudo chown yammr:yammr /etc/yammr/config.toml` |
| `{badmatch,{error,not_found}}` and `yammr_app,oidc_config` | A required `[oidc]` setting is missing or misspelled | Compare with [section 7](#7-configure-yammr) |
| `{badmatch,{error,not_found}}` and `yammr_app,proxy_config` | A required `[upstream]` setting is missing | As above |
| `{badmatch,{error,not_found}}` and `yammr_app,start` | `[server] port` is missing | As above |
| A crash mentioning `tomerl` | The file is not valid TOML (often a missing quote) | Check quotes and brackets |
| A crash mentioning `oidcc_provider_configuration_worker` | yammr could not fetch Globus's configuration at start-up | Check the issuer is exactly `https://auth.globus.org`, and that `curl https://auth.globus.org/.well-known/openid-configuration` works from the AWS host |
| `eaddrinuse` | Something else is using port 4434 | `sudo ss -ltnp \| grep 4434` |
| A crash mentioning `yammr_tokens` and `eacces` | The `yammr` user cannot write to `/var/lib/yammr` | `sudo chown yammr:yammr /var/lib/yammr` |

The first three rows were observed on a laptop build; the others are inferred from the source.

### Sign-in problems

| You see | Cause | Fix |
|---|---|---|
| A Globus error page mentioning the redirect URI | `client_redirect_uri` in the config and the redirect registered at Globus differ | Make them identical: `https`, the name, `/yammr/auth/callback`, no final `/` |
| A Globus error page about an unknown scope | yammr asked for a scope Globus does not offer | Make sure `scopes = ["openid", "profile", "email"]` is in `[oidc]` |
| Back at yammr's sign-in page with "Sign-in didn't complete" | The exchange with Globus failed | Read the log; see the next two rows |
| Log: `Token exchange failed: ...` | Usually a wrong client secret or client ID. See also the note below. | Re-copy both from Globus |
| Log: `State did not match` or `Missing some other state/code` | Globus sent back an error instead of a code, or the reply was tampered with | Read the log line for the reason Globus gave |
| The browser bounces between yammr and Globus without end | The short-lived sign-in cookie is being dropped | Use the `https://` address, and the same host name as in `client_redirect_uri`. Make sure you are running the `globus-setup-guide` branch. |
| Sign-in works but the dashboard sends you back to sign-in | The session cookie is not being kept | Check `public_url` starts with `https://` and that you browse over HTTPS |
| Log shows nothing at all about sign-in | Log level is still `warning` | Repeat "Make sign-in problems visible" in [section 6](#6-install-erlang-and-build-yammr) and restart |

> **A known uncertainty: "Token exchange failed" with a signature or key error.** Globus signs
> its identity tokens with an algorithm called RS512. A different project that uses Globus needed
> special handling because Globus's published key list labelled its key differently. Whether the
> library yammr uses (`oidcc`) is affected has not been tested. On a laptop build yammr did load
> Globus's configuration and build the sign-in redirect correctly; the step after login is the
> untested part. If you hit this, the log line after `Token exchange failed:` is what a developer
> needs to see.

### API request problems

| You see | Cause | Fix |
|---|---|---|
| `401` `Invalid token` | The `yk_` token is wrong, revoked, or replaced by a newer one | Generate a new token on the dashboard |
| `400` with an empty body | The `Authorization` header is malformed, for example an empty variable | Check `echo $YAMMR_API_KEY` |
| `403` `forbidden` | The path is not one of the four yammr relays | See [section 12](#12-first-sign-in-and-first-request) |
| `502` `Connection refused at upstream` | Nothing is answering on `127.0.0.1:30000` | Tunnel or vLLM is down; run tests 1 and 2 above. yammr answers `502` even for a bad token when the upstream is down. |
| `504` `Timeout connecting to upstream` | The model took longer than `response_timeout_ms` to start answering | Raise it, or use `"stream": true` |
| `401` whose body does not mention "Invalid token" | vLLM rejected yammr's key | `api_token` in yammr's config and `VLLM_API_KEY` on the GPU node differ. With the Slurm script, every new job has a new key unless you fixed it. |
| `502 Bad Gateway`, an HTML page from nginx | yammr is not running | `sudo systemctl status yammr` |
| `413 Request Entity Too Large` | Request body over 8 MB | Send less, or smaller images |
| A streamed answer stops part-way | No data for longer than `response_timeout_ms`, or nginx's `proxy_read_timeout` | Raise both |
| Streaming answers arrive all at once | nginx is buffering | Check `proxy_buffering off` survived certbot's edit of `/etc/nginx/conf.d/yammr.conf` |

### Tunnel problems

On the **[GPU node]**, `sudo journalctl -u yammr-tunnel -n 30 --no-pager` shows what SSH said.

| You see | Cause | Fix |
|---|---|---|
| `Connection timed out` | The security group does not allow the GPU node's address, or your site blocks outbound SSH | Recheck the address with `curl -s https://checkip.amazonaws.com`; ask your network team about outbound port 22 |
| `Permission denied (publickey)` | The public key on the AWS host does not match, or file permissions are wrong | Recheck `authorized_keys` (one line, mode 600, owned by `yammr-tunnel`) |
| `remote port forwarding failed for listen port 30000` | The port is already taken by an older tunnel, or `PermitListen` does not match | On the AWS host: `sudo ss -ltnp \| grep 30000`; wait a minute for a stale session to clear |
| `Host key verification failed` | The AWS host was rebuilt and has a new identity | On the GPU node: `sudo -u yammr-tunnel ssh-keygen -R yammr.example.org`, then repeat step 4 of [section 11](#11-connect-the-two-with-a-reverse-ssh-tunnel) |

### Web server and certificate problems

| You see | Cause | Fix |
|---|---|---|
| certbot: challenge failed | DNS does not point at the AWS host yet, or port 80 is closed | `dig +short yammr.example.org`; check the security group |
| nginx `502` only when SELinux is enforcing | SELinux forbids nginx from connecting to yammr | `sudo setsebool -P httpd_can_network_connect 1` |
| Browser warns about the certificate | You are using the IP address or a different name | Use the exact DNS name |

---

## 15. Security checklist and known limitations

### Checklist

- [ ] Security group allows only ports 22 (from two known addresses), 80, and 443.
- [ ] Port 4434 is **not** reachable from outside: from your laptop,
      `curl -m 5 http://yammr.example.org:4434/` times out.
- [ ] `/etc/yammr/config.toml` is mode 600 and owned by `yammr`.
- [ ] "Required Identity" is set on the Globus registration.
- [ ] The redirect list at Globus contains only addresses you use.
- [ ] vLLM is published on `127.0.0.1` only: from another machine at your site,
      `curl -m 5 http://GPU-NODE:8000/v1/models` fails.
- [ ] The `yammr-tunnel` account on the AWS host cannot get a shell:
      `ssh yammr-tunnel@yammr.example.org` from the GPU node does not give a prompt.
- [ ] The Globus client secret, the upstream key, and backups are stored in a password manager,
      not in email or Git.
- [ ] `sudo certbot renew --dry-run` succeeds.
- [ ] System updates are applied regularly on both machines (`sudo dnf upgrade`,
      `sudo apt upgrade`).

### Known limitations of yammr

These are properties of the software in the version this guide uses, not mistakes in your setup.

| Limitation | Consequence | What you can do |
|---|---|---|
| No access list of its own | Anyone Globus lets through gets a token | Set Required Identity at Globus; a per-user or per-group allow-list in yammr would be a worthwhile addition |
| Users are identified by the `email` claim only | Anyone for whom Globus reports no email is treated as one shared user called `unknown` | Keep the `email` scope; watch for `unknown` in the log |
| No quotas, rate limits, or usage accounting | One user can occupy the whole model; dashboard usage figures are placeholders | Use vLLM's `--max-num-seqs` as a ceiling; review nginx logs |
| One token per user, with no expiry | A leaked token works until revoked | Ask users to regenerate periodically |
| One model server | No fail-over, no choice of models | See [Appendix B](#19-appendix-b-what-changes-on-newer-yammr-branches) |
| Sessions held in memory | A restart signs web users out | Restart at quiet times |
| Secrets in the config file in plain text | Anyone who can read the file has them | Keep mode 600; restrict who has sudo |
| Listens on all interfaces, unencrypted | Relies on the security group | Never open 4434 |
| No health-check address | Monitoring must use `/` (expect 200) | |
| Request body limit of 8 MB; query strings are not forwarded | Very large image requests fail | |
| Hidden `/system` page shows made-up models | Cosmetic | Ignore it |
| No automated tests | Upgrades may break things | Re-run [section 16](#16-validation-checklist) after upgrading |

---

## 16. Validation checklist

Work through this on the real machines. Tick each line or note what you had to change; those
notes are what will turn "not yet run" into "tested" in the next version of this guide.

**AWS host**

- [ ] Section 4: instance up, `dig` returns the Elastic IP, SSH works.
- [ ] Section 6: Erlang builds; the `erl` check prints `OTP 29` and an OpenSSL line.
- [ ] Section 6: `rebar3 as prod release` ends with "Release successfully assembled".
- [ ] Section 8: `systemctl status yammr` is active; local `curl` gives `200` then "Invalid token".
- [ ] Section 8: `sudo systemctl stop yammr` returns within a few seconds.
- [ ] Section 9: `nginx -t` passes; certbot succeeds; HTTPS gives `200`; HTTP redirects.

**Globus**

- [ ] Section 5: registration created as described; note any field names that differed.
- [ ] Section 9: sign-in completes and the dashboard shows your name.
- [ ] The dashboard shows `https://yammr.example.org/v1` and model `kimi-k3` in its examples.
- [ ] Sign-in is refused for an account without an identity at your institution.

**GPU node**

- [ ] Section 10, steps 1 to 3: eight GPUs visible on the host and inside a container.
- [ ] Section 10, step 5: download completes, about 1.5 T on disk.
- [ ] Section 10, step 7: note the image tag that worked, and how long loading took.
- [ ] Section 10, step 8: model list and a reply; `401` without the key.
- [ ] Section 10, step 9: the service survives a reboot.
- [ ] Section 10, Slurm alternative (if used): job starts, banner printed, model list returned;
      note the image and Python version that worked.

**Tunnel and end to end**

- [ ] Section 11, step 4: manual tunnel works; model list visible from the AWS host.
- [ ] Section 11, step 5: the service reconnects after `sudo systemctl restart sshd` on the AWS
      host.
- [ ] Section 12: token generated; `curl` model list, a reply, and a streamed reply that arrives
      gradually.
- [ ] Section 12: a request that takes more than a minute to start answering still succeeds.
- [ ] Section 15: every line of the security checklist.

---

## 17. References

**yammr**

- Original project: <https://github.com/LincolnBryant/yammr>

**Sign-in**

- Globus Auth developer guide (registering an application): <https://docs.globus.org/api/auth/developer-guide/>
- Globus Auth API reference: <https://docs.globus.org/api/auth/reference/>
- Globus's OIDC configuration document: <https://auth.globus.org/.well-known/openid-configuration>
- Globus application registrations: <https://app.globus.org/settings/developers>
- OpenID Connect, explained by its authors: <https://openid.net/developers/how-connect-works/>
- A comparable deployment guide using Globus sign-in (ORCD Rental Portal):
  <https://github.com/christophernhill/orcd-rental-deployment/blob/main/docs/admin-guide.md>
- `oidcc`, the OIDC library yammr uses: <https://hexdocs.pm/oidcc/>

**AWS host**

- Amazon Linux 2023 user guide: <https://docs.aws.amazon.com/linux/al2023/ug/>
- EC2 security groups: <https://docs.aws.amazon.com/AWSEC2/latest/UserGuide/ec2-security-groups.html>
- nginx reverse proxy guide: <https://docs.nginx.com/nginx/admin-guide/web-server/reverse-proxy/>
- certbot instructions: <https://certbot.eff.org/instructions>
- Let's Encrypt, how it works: <https://letsencrypt.org/how-it-works/>
- systemd unit files: <https://www.freedesktop.org/software/systemd/man/latest/systemd.service.html>

**Erlang**

- Building Erlang/OTP from source: <https://www.erlang.org/doc/system/install.html>
- Erlang downloads: <https://www.erlang.org/downloads>
- rebar3: <https://rebar3.org/docs/getting-started/>

**Model and GPUs**

- Kimi-K3 model page: <https://huggingface.co/moonshotai/Kimi-K3>
- vLLM recipe for Kimi-K3: <https://recipes.vllm.ai/moonshotai/Kimi-K3>
- vLLM installation on AMD GPUs: <https://docs.vllm.ai/en/latest/getting_started/installation/gpu.html>
- vLLM server options: <https://docs.vllm.ai/en/latest/cli/serve.html>
- vLLM container images for ROCm: <https://hub.docker.com/r/vllm/vllm-openai-rocm>
- AMD GPU driver installation: <https://instinct.docs.amd.com/projects/amdgpu-docs/en/latest/>
- ROCm documentation and release notes: <https://rocm.docs.amd.com/en/latest/>
- ROCm in Docker: <https://rocm.docs.amd.com/projects/install-on-linux/en/latest/how-to/docker.html>
- `amd-smi` command reference: <https://rocm.docs.amd.com/projects/amdsmi/en/latest/how-to/amdsmi-cli-tool.html>
- Slurm `sbatch` manual: <https://slurm.schedmd.com/sbatch.html>
- Apptainer user guide: <https://apptainer.org/docs/user/latest/>
- Hugging Face command-line tool: <https://huggingface.co/docs/huggingface_hub/en/guides/cli>
- OpenAI API reference (the request format): <https://platform.openai.com/docs/api-reference/chat>

**Tunnel**

- OpenSSH `ssh` manual (see `-R`): <https://man.openbsd.org/ssh>
- OpenSSH `sshd_config` manual (see `PermitListen`, `Match`): <https://man.openbsd.org/sshd_config>
- autossh: <https://www.harding.motd.ca/autossh/>

---

## 18. Appendix A: try sign-in on your laptop first

**Status: tested on a laptop build up to the redirect to Globus. The login itself is not yet
run.**

Globus allows `http://localhost` as a redirect for testing. This lets you check the Globus
registration and yammr's sign-in before any AWS work, and it is the quickest way to settle the
uncertainty described in [section 14](#14-troubleshooting).

1. At Globus, make sure `http://localhost:4434/yammr/auth/callback` is in the registration's
   redirect list ([section 5](#5-register-yammr-with-globus)).
2. **[laptop]** Install Erlang and rebar3. On a Mac: `brew install erlang rebar3`.
3. In the yammr directory, create `local.toml` (files ending `.toml` are ignored by Git, so the
   secret will not be committed):

   ```toml
   [server]
   port = 4434
   db_path = "/tmp/yammr-local/user_tokens.dets"

   [upstream]
   host = "127.0.0.1"
   port = 30000
   api_token = "unused"

   [oidc]
   issuer = "https://auth.globus.org"
   client_redirect_uri = "http://localhost:4434/yammr/auth/callback"
   client_id = "YOUR_CLIENT_ID"
   client_secret = "YOUR_CLIENT_SECRET"
   scopes = ["openid", "profile", "email"]
   ```

4. Start yammr and turn up logging:

   ```bash
   YAMMR_CONFIG_PATH=$PWD/local.toml rebar3 shell
   ```

   At the `1>` prompt that appears, type:

   ```erlang
   logger:set_primary_config(level, info).
   ```

5. Open `http://localhost:4434/` (type `localhost`, not `127.0.0.1`) and sign in.

Success is landing on the dashboard, with `Sign-in complete for you@example.org` in the terminal.
If sign-in loops in Safari, try Chrome or Firefox: browsers differ in whether they keep a
"secure" cookie on `http://localhost`. To stop yammr, type `q().` at the prompt.

No model server is needed for this test. API requests would return `502`.

---

## 19. Appendix B: what changes on newer yammr branches

This guide is based on yammr's `main` branch as of 4 November 2026 (commit `e6a0d51`) plus the
changes on `globus-setup-guide`. The original project has newer work in progress. Checked on
7 December 2026:

| Branch | State | What would change for you |
|---|---|---|
| `lb/thxgiving` (6 December) | In progress | Setting names: `port` becomes `http_port`, `tls_port` becomes `https_port`. `db_path` becomes a directory for a new storage engine (Khepri) instead of a single file. The beginnings of support for several model servers exist, but requests still go to the single `[upstream]`. |
| `lb/work` (7 November) | Not merged into the above | Makes HTTPS inside yammr mandatory and tightens all cookies to "strict", which would break sign-in through an external provider such as Globus. |

None of these branches contains the changes this guide depends on. If you move to a newer
version:

1. Re-check [section 7](#7-configure-yammr) against that version's `config.toml.example`.
2. Confirm the sign-in cookie is still "lax" (in `src/yammr_auth_handler.erl`).
3. Re-run the [validation checklist](#16-validation-checklist).

### What the `globus-setup-guide` branch changes in yammr

For reference, and for anyone proposing these changes to the original project:

| Change | Why |
|---|---|
| Sign-in cookie is `SameSite=Lax` instead of `Strict` | A strict cookie is not sent when the browser returns from Globus, so sign-in could never complete |
| `[oidc] scopes` setting | Globus does not list `offline_access`, which yammr always requested |
| `[server] public_url` setting | Behind nginx, yammr saw plain HTTP and showed `http://` addresses and an insecure session cookie |
| `[upstream] model` setting | The dashboard examples named a fixed model unrelated to the real one |
| `[upstream] response_timeout_ms` setting | Fixed limits of 5 and 30 seconds are too short for a large model |
| A release build (`rebar3 as prod release`) with the libraries it needs listed | The only way to run yammr was an interactive developer shell |
| Clean shutdown | The program ignored the normal stop request, so `systemctl stop` would hang |
| Erlang management port limited to this machine | It was open on all network interfaces with a guessable password |
| Log messages say "IdP" instead of "Okta" | Less confusing with Globus |

All new settings are optional; without them yammr behaves as before.
