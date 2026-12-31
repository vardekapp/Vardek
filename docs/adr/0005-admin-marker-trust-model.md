# Keep Admin a header marker behind one gate, not a separate origin

Admin and the dashboard are separate windows but share the `vardek-app://local` origin,
so the daemon cannot tell them apart. `X-Vardek-Admin: 1` is therefore a convention, not
authentication: any script running in that origin can send it and act as Admin (approve
widgets, write secrets, change config). Widgets and other pages cannot, because trusted
pages run under CSP `script-src 'self'` and the native bridge answers only the trusted main
frame. We considered serving Admin from its own scheme with the shell attesting the caller
on each request, and a per-session capability token. We chose neither: the threat they
close already requires script execution inside the trusted origin, a token held in page
code is readable by anything in that origin, and attestation changes ADR 0004's session
model and shell routing for that one case.

Instead the marker is enforced in one place. A single daemon function reads the header, and
every route that only Admin calls goes through it, including the read-only ones (system
info, sensors, brightness, power, update check). A test lists those routes and fails if any
accepts the relay header alone. Add every new Admin-only route to that list. Routes the dashboard or widgets use stay open.

Revisit, and prefer a separate Admin scheme with shell-attested origin, if any of these
happens: a CSP bypass or script injection in the dashboard origin is found; the widget
message relay in `runtime.js` is found to let a widget influence a request's headers;
or a second trusted page that handles untrusted content is added to the origin. The
accepted residual risk until then: a bug that runs script in the trusted origin is
equivalent to Admin.
