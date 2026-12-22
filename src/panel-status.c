/* panel-status: what the panel (eww, Mod+Space) shows besides the clock, as one JSON line per
 * change: {"vol", "muted", "icon", "upd", "ptt_off"}. eww reads it with deflisten.
 *
 * Event driven, nothing runs while nothing changes: the default output's volume and mute come
 * from PipeWire's Pulse server (pipewire-pulse, the same scale wpctl prints), the pause flag
 * ($XDG_RUNTIME_DIR/ptt-off) and the update count (~/.cache/sys-updates.json, written by
 * sys-updates) through inotify. Every source may be missing (no audio server yet, no cache):
 * the panel then shows neutral values, never an error. Ends when eww closes the pipe (SIGPIPE).
 * Built by setup.sh (gcc, libpulse).
 */
#include <errno.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/inotify.h>
#include <sys/stat.h>
#include <unistd.h>

#include <pulse/pulseaudio.h>

static struct {
	pa_mainloop *ml;
	pa_mainloop_api *api;
	pa_context *ctx;
	int vol;
	bool muted, have_sink, ptt_off;
	char upd[1024];
	char ptt_flag[PATH_MAX], cache_dir[PATH_MAX], cache_file[PATH_MAX + 32];
	int inotify, wd_runtime, wd_cache;
	char last[2048];
} S;

static void connect_ctx(void);

/* one line on stdout, only when something the panel shows changed */
static void emit(void)
{
	int vol = S.have_sink ? S.vol : 0;
	bool muted = S.have_sink ? S.muted : true;
	const char *icon = muted ? "\U000f0581" : vol < 34 ? "\U000f057f" : vol < 67 ? "\U000f0580" : "\U000f057e";
	char line[sizeof(S.last)];
	snprintf(line, sizeof(line), "{\"vol\": %d, \"muted\": %s, \"icon\": \"%s\", \"upd\": %s, \"ptt_off\": %s}",
		 vol, muted ? "true" : "false", icon, S.upd, S.ptt_off ? "true" : "false");
	if (strcmp(line, S.last) == 0)
		return;
	strcpy(S.last, line);
	puts(line);
	fflush(stdout);
}

/* ---- the update count: sys-updates' own JSON object, or nothing pending ---- */

static void read_updates(void)
{
	static const char *none = "{\"text\": \"\", \"class\": \"\", \"tooltip\": \"\"}";
	char buf[sizeof(S.upd)];
	size_t n = 0;
	FILE *f = fopen(S.cache_file, "r");
	if (f) {
		n = fread(buf, 1, sizeof(buf) - 1, f);
		fclose(f);
	}
	buf[n] = '\0';
	while (n && (buf[n - 1] == '\n' || buf[n - 1] == ' '))
		buf[--n] = '\0';
	/* a whole JSON object (sys-updates writes it atomically), else nothing pending */
	if (n && buf[0] == '{' && buf[n - 1] == '}' && !memchr(buf, '\n', n))
		snprintf(S.upd, sizeof(S.upd), "%s", buf);
	else
		snprintf(S.upd, sizeof(S.upd), "%s", none);
}

static void read_ptt(void) { S.ptt_off = access(S.ptt_flag, F_OK) == 0; }

static void on_inotify(pa_mainloop_api *a, pa_io_event *e, int fd, pa_io_event_flags_t f, void *u)
{
	char buf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
	ssize_t n;
	bool upd = false, ptt = false;
	while ((n = read(fd, buf, sizeof(buf))) > 0) {
		for (char *p = buf; p < buf + n;) {
			struct inotify_event *ev = (struct inotify_event *)p;
			if (ev->len && ev->wd == S.wd_runtime && strcmp(ev->name, "ptt-off") == 0)
				ptt = true;
			else if (ev->len && ev->wd == S.wd_cache && strcmp(ev->name, "sys-updates.json") == 0)
				upd = true;
			p += sizeof(*ev) + ev->len;
		}
	}
	if (ptt)
		read_ptt();
	if (upd)
		read_updates();
	if (ptt || upd)
		emit();
}

/* ---- the default output (Pulse API of PipeWire) ---- */

static void on_sink(pa_context *c, const pa_sink_info *i, int eol, void *u)
{
	if (eol < 0) {   /* the default sink is gone (no output at all) */
		S.have_sink = false;
		emit();
		return;
	}
	if (eol > 0 || !i)
		return;
	S.have_sink = true;
	S.muted = i->mute;
	S.vol = (int)((pa_cvolume_avg(&i->volume) * 100.0 + PA_VOLUME_NORM / 2.0) / PA_VOLUME_NORM);
	emit();
}

static void on_server(pa_context *c, const pa_server_info *i, void *u)
{
	if (!i || !i->default_sink_name) {
		S.have_sink = false;
		emit();
		return;
	}
	pa_operation *o = pa_context_get_sink_info_by_name(c, i->default_sink_name, on_sink, NULL);
	if (o)
		pa_operation_unref(o);
}

static void refresh(pa_context *c)
{
	/* the default may have changed too: ask the server first, then that sink */
	pa_operation *o = pa_context_get_server_info(c, on_server, NULL);
	if (o)
		pa_operation_unref(o);
}

static void on_event(pa_context *c, pa_subscription_event_type_t t, uint32_t idx, void *u)
{
	refresh(c);
}

static void on_retry(pa_mainloop_api *a, pa_time_event *e, const struct timeval *tv, void *u)
{
	a->time_free(e);
	connect_ctx();
}

static void on_state(pa_context *c, void *u)
{
	switch (pa_context_get_state(c)) {
	case PA_CONTEXT_READY: {
		pa_context_set_subscribe_callback(c, on_event, NULL);
		pa_operation *o = pa_context_subscribe(c, PA_SUBSCRIPTION_MASK_SINK |
							      PA_SUBSCRIPTION_MASK_SERVER, NULL, NULL);
		if (o)
			pa_operation_unref(o);
		refresh(c);
		break;
	}
	case PA_CONTEXT_FAILED:
	case PA_CONTEXT_TERMINATED: {
		/* no audio server (yet, or restarted): neutral values, try again in 2 s */
		S.have_sink = false;
		emit();
		pa_context_unref(S.ctx);
		S.ctx = NULL;
		struct timeval tv;
		pa_timeval_add(pa_gettimeofday(&tv), 2 * PA_USEC_PER_SEC);
		S.api->time_new(S.api, &tv, on_retry, NULL);
		break;
	}
	default:
		break;
	}
}

static void connect_ctx(void)
{
	S.ctx = pa_context_new(S.api, "panel-status");
	pa_context_set_state_callback(S.ctx, on_state, NULL);
	/* NOAUTOSPAWN: never start a sound server of its own */
	if (pa_context_connect(S.ctx, NULL, PA_CONTEXT_NOAUTOSPAWN, NULL) < 0)
		on_state(S.ctx, NULL);
}

static void mkdirs(const char *path)
{
	char tmp[PATH_MAX];
	snprintf(tmp, sizeof(tmp), "%s", path);
	for (char *p = tmp + 1; *p; p++)
		if (*p == '/') {
			*p = '\0';
			mkdir(tmp, 0755);
			*p = '/';
		}
	mkdir(tmp, 0755);
}

int main(void)
{
	const char *rt = getenv("XDG_RUNTIME_DIR");
	const char *home = getenv("HOME");
	const char *xc = getenv("XDG_CACHE_HOME");
	if (!rt || !home) {
		fprintf(stderr, "panel-status: XDG_RUNTIME_DIR and HOME must be set\n");
		return 1;
	}
	snprintf(S.ptt_flag, sizeof(S.ptt_flag), "%s/ptt-off", rt);
	if (xc && *xc)
		snprintf(S.cache_dir, sizeof(S.cache_dir), "%s", xc);
	else
		snprintf(S.cache_dir, sizeof(S.cache_dir), "%s/.cache", home);
	snprintf(S.cache_file, sizeof(S.cache_file), "%s/sys-updates.json", S.cache_dir);
	mkdirs(S.cache_dir);   /* watched below even before sys-updates first runs */

	S.ml = pa_mainloop_new();
	S.api = pa_mainloop_get_api(S.ml);

	S.inotify = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
	S.wd_runtime = inotify_add_watch(S.inotify, rt, IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM);
	S.wd_cache = inotify_add_watch(S.inotify, S.cache_dir, IN_MOVED_TO | IN_CLOSE_WRITE | IN_DELETE);
	S.api->io_new(S.api, S.inotify, PA_IO_EVENT_INPUT, on_inotify, NULL);

	read_ptt();
	read_updates();
	emit();   /* at once: the panel never waits for the audio server */
	connect_ctx();

	int ret = 0;
	pa_mainloop_run(S.ml, &ret);
	return ret;
}
