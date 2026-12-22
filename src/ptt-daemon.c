/* ptt-daemon: push-to-talk for selected apps only (user service, ptt.service).
 *
 * Watches PipeWire for microphone streams of PTT_APPS (default: Discord) and keeps them muted,
 * unmuting them only while PTT_KEY (default BTN_SIDE = first mouse side button) is held on any
 * mouse. The mouse is read through evdev, below the compositor, so it works whatever window is
 * focused. Other apps' microphones are never touched. `ptt-toggle` pauses/resumes it through
 * $XDG_RUNTIME_DIR/ptt-off.
 *
 * Event driven, no polling: PipeWire's registry for streams, evdev for the button, inotify for
 * mouse hotplug (/dev/input) and the pause flag. Built by setup.sh (gcc, libpipewire).
 */
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <linux/input.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/inotify.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include <pipewire/pipewire.h>
#include <spa/param/props.h>
#include <spa/pod/builder.h>
#include <spa/utils/result.h>

#define MAX_DEVICES 32
#define MAX_APPS 16
#define BITS_PER_LONG (sizeof(long) * 8)
#define NLONGS(n) (((n) + BITS_PER_LONG - 1) / BITS_PER_LONG)

struct device {
	int fd;
	bool held;
	char path[64];
	struct spa_source *source;
};

struct stream {
	struct spa_list link;
	uint32_t id;
	bool decided, ptt;
	struct pw_proxy *proxy;
	struct spa_hook listener;
};

static struct {
	struct pw_main_loop *main;
	struct pw_loop *loop;
	struct pw_context *context;
	struct pw_core *core;
	struct pw_registry *registry;
	struct spa_hook core_listener, registry_listener;
	struct spa_list streams;
	struct spa_source *retry;
	int sync_seq;
	bool exiting;

	struct device devices[MAX_DEVICES];
	int key;
	const char *key_name;
	char *apps[MAX_APPS];
	int n_apps;

	int inotify;
	int wd_input, wd_runtime;
	char off_flag[256];
	bool paused;
} S;

static const struct { const char *name; int code; } KEYS[] = {
	{"BTN_SIDE", BTN_SIDE}, {"BTN_EXTRA", BTN_EXTRA}, {"BTN_FORWARD", BTN_FORWARD},
	{"BTN_BACK", BTN_BACK}, {"BTN_MIDDLE", BTN_MIDDLE}, {"BTN_TASK", BTN_TASK},
	{"BTN_RIGHT", BTN_RIGHT}, {"BTN_LEFT", BTN_LEFT},
};

static void log_msg(const char *fmt, ...) __attribute__((format(printf, 1, 2)));
static void log_msg(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	vprintf(fmt, ap);
	va_end(ap);
	putchar('\n');
	fflush(stdout);
}

static bool any_held(void)
{
	for (int i = 0; i < MAX_DEVICES; i++)
		if (S.devices[i].fd >= 0 && S.devices[i].held)
			return true;
	return false;
}

/* ---- PipeWire: the PTT apps' mic streams ---- */

static void set_mute(struct stream *s, bool muted)
{
	uint8_t buf[256];
	struct spa_pod_builder b = SPA_POD_BUILDER_INIT(buf, sizeof(buf));
	struct spa_pod *pod = spa_pod_builder_add_object(&b,
		SPA_TYPE_OBJECT_Props, SPA_PARAM_Props,
		SPA_PROP_mute, SPA_POD_Bool(muted));
	pw_node_set_param((struct pw_node *)s->proxy, SPA_PARAM_Props, 0, pod);
}

static void set_mute_all(bool muted)
{
	struct stream *s;
	spa_list_for_each(s, &S.streams, link)
		if (s->ptt)
			set_mute(s, muted);
}

/* the state a stream must have right now: muted unless paused or the button is held */
static bool want_muted(void) { return !S.paused && !any_held(); }

static bool is_ptt_stream(const struct spa_dict *props)
{
	const char *cls = spa_dict_lookup(props, PW_KEY_MEDIA_CLASS);
	if (!cls || strcmp(cls, "Stream/Input/Audio") != 0)
		return false;
	static const char *keys[] = {PW_KEY_APP_NAME, PW_KEY_APP_PROCESS_BINARY, PW_KEY_NODE_NAME,
				     PW_KEY_APP_ID, "pipewire.access.portal.app_id"};
	for (size_t k = 0; k < SPA_N_ELEMENTS(keys); k++) {
		const char *v = spa_dict_lookup(props, keys[k]);
		if (!v)
			continue;
		for (int a = 0; a < S.n_apps; a++)
			if (strcasestr(v, S.apps[a]))
				return true;
	}
	return false;
}

static void stream_free(struct stream *s)
{
	spa_list_remove(&s->link);
	spa_hook_remove(&s->listener);
	pw_proxy_destroy(s->proxy);
	free(s);
}

static void log_streams(void)
{
	char ids[256] = "";
	size_t n = 0;
	struct stream *s;
	spa_list_for_each(s, &S.streams, link)
		if (s->ptt && n < sizeof(ids) - 12)
			n += snprintf(ids + n, sizeof(ids) - n, "%s%u", n ? ", " : "", s->id);
	log_msg("ptt streams: [%s]", ids);
}

static void node_info(void *data, const struct pw_node_info *info)
{
	struct stream *s = data;
	if (s->decided || !info->props || !(info->change_mask & PW_NODE_CHANGE_MASK_PROPS))
		return;
	s->decided = true;
	if (!is_ptt_stream(info->props))
		return;   /* another app's mic: never touched (proxy kept until it goes away) */
	s->ptt = true;
	log_streams();
	/* always set the state explicitly: a new stream may arrive muted (a previous session)
	 * while paused or while the button is held */
	set_mute(s, want_muted());
}

static const struct pw_node_events node_events = {
	PW_VERSION_NODE_EVENTS,
	.info = node_info,
};

static void registry_global(void *data, uint32_t id, uint32_t permissions, const char *type,
			    uint32_t version, const struct spa_dict *props)
{
	if (strcmp(type, PW_TYPE_INTERFACE_Node) != 0)
		return;
	/* only streams: the global's props already carry media.class */
	const char *cls = props ? spa_dict_lookup(props, PW_KEY_MEDIA_CLASS) : NULL;
	if (cls && strcmp(cls, "Stream/Input/Audio") != 0)
		return;
	struct stream *s = calloc(1, sizeof(*s));
	if (!s)
		return;
	s->id = id;
	s->proxy = pw_registry_bind(S.registry, id, PW_TYPE_INTERFACE_Node, PW_VERSION_NODE, 0);
	if (!s->proxy) {
		free(s);
		return;
	}
	spa_list_append(&S.streams, &s->link);
	pw_proxy_add_object_listener(s->proxy, &s->listener, &node_events, s);
}

static void registry_global_remove(void *data, uint32_t id)
{
	struct stream *s, *t;
	spa_list_for_each_safe(s, t, &S.streams, link)
		if (s->id == id) {
			bool was = s->ptt;
			stream_free(s);
			if (was)
				log_streams();
		}
}

static const struct pw_registry_events registry_events = {
	PW_VERSION_REGISTRY_EVENTS,
	.global = registry_global,
	.global_remove = registry_global_remove,
};

static void pw_disconnect(void);
static void schedule_connect(int seconds);

static void core_error(void *data, uint32_t id, int seq, int res, const char *message)
{
	if (id == PW_ID_CORE && res == -EPIPE) {   /* PipeWire went away (restart, logout) */
		log_msg("pipewire disconnected: %s", message);
		pw_disconnect();
		schedule_connect(2);
	}
}

static void core_done(void *data, uint32_t id, int seq)
{
	if (S.exiting && id == PW_ID_CORE && seq == S.sync_seq)
		pw_main_loop_quit(S.main);
}

static const struct pw_core_events core_events = {
	PW_VERSION_CORE_EVENTS,
	.error = core_error,
	.done = core_done,
};

static void pw_disconnect(void)
{
	struct stream *s, *t;
	spa_list_for_each_safe(s, t, &S.streams, link)
		stream_free(s);
	if (S.registry) {
		spa_hook_remove(&S.registry_listener);
		pw_proxy_destroy((struct pw_proxy *)S.registry);
		S.registry = NULL;
	}
	if (S.core) {
		spa_hook_remove(&S.core_listener);
		pw_core_disconnect(S.core);
		S.core = NULL;
	}
}

static void pw_connect(void)
{
	S.core = pw_context_connect(S.context, NULL, 0);
	if (!S.core) {
		schedule_connect(5);
		return;
	}
	pw_core_add_listener(S.core, &S.core_listener, &core_events, NULL);
	S.registry = pw_core_get_registry(S.core, PW_VERSION_REGISTRY, 0);
	pw_registry_add_listener(S.registry, &S.registry_listener, &registry_events, NULL);
}

static void on_retry(void *data, uint64_t expirations)
{
	if (!S.core)
		pw_connect();
}

static void schedule_connect(int seconds)
{
	struct timespec ts = {.tv_sec = seconds};
	pw_loop_update_timer(S.loop, S.retry, &ts, NULL, false);
}

/* ---- evdev: the button on every mouse that has it ---- */

static void on_input(void *data, int fd, uint32_t mask);

static bool has_key(int fd, int key)
{
	unsigned long bits[NLONGS(KEY_MAX + 1)] = {0};
	if (ioctl(fd, EVIOCGBIT(EV_KEY, sizeof(bits)), bits) < 0)
		return false;
	return bits[key / BITS_PER_LONG] & (1UL << (key % BITS_PER_LONG));
}

static void device_try(const char *name)
{
	if (strncmp(name, "event", 5) != 0)
		return;
	char path[64];
	snprintf(path, sizeof(path), "/dev/input/%s", name);
	int free_slot = -1;
	for (int i = 0; i < MAX_DEVICES; i++) {
		if (S.devices[i].fd >= 0 && strcmp(S.devices[i].path, path) == 0)
			return;   /* already watched */
		if (S.devices[i].fd < 0 && free_slot < 0)
			free_slot = i;
	}
	if (free_slot < 0)
		return;
	/* readable only for mice (udev uaccess rule): keyboards fail here */
	int fd = open(path, O_RDONLY | O_NONBLOCK | O_CLOEXEC);
	if (fd < 0)
		return;
	if (!has_key(fd, S.key)) {
		close(fd);
		return;
	}
	char devname[128] = "?";
	ioctl(fd, EVIOCGNAME(sizeof(devname)), devname);
	struct device *d = &S.devices[free_slot];
	d->fd = fd;
	d->held = false;
	snprintf(d->path, sizeof(d->path), "%s", path);
	d->source = pw_loop_add_io(S.loop, fd, SPA_IO_IN | SPA_IO_HUP | SPA_IO_ERR, false, on_input, d);
	log_msg("watching %s (%s)", devname, path);
}

static void device_drop(struct device *d)
{
	bool was = any_held();
	pw_loop_destroy_source(S.loop, d->source);
	close(d->fd);
	d->fd = -1;
	d->held = false;
	log_msg("lost %s", d->path);
	if (was && !any_held() && !S.paused)   /* unplugged mid-press: close the mic */
		set_mute_all(true);
}

static void on_input(void *data, int fd, uint32_t mask)
{
	struct device *d = data;
	struct input_event ev[32];
	for (;;) {
		ssize_t n = read(fd, ev, sizeof(ev));
		if (n < 0) {
			if (errno == EAGAIN || errno == EINTR)
				return;
			device_drop(d);   /* ENODEV: unplugged */
			return;
		}
		if (n == 0) {
			device_drop(d);
			return;
		}
		for (size_t i = 0; i < (size_t)n / sizeof(ev[0]); i++) {
			if (ev[i].type != EV_KEY || ev[i].code != S.key || ev[i].value == 2)
				continue;
			bool was = any_held();
			d->held = ev[i].value != 0;
			if (any_held() != was && !S.paused)
				set_mute_all(!any_held());
		}
	}
}

static void scan_devices(void)
{
	DIR *dir = opendir("/dev/input");
	if (!dir)
		return;
	struct dirent *e;
	while ((e = readdir(dir)))
		device_try(e->d_name);
	closedir(dir);
}

/* ---- inotify: mouse hotplug and the pause flag ---- */

static void update_paused(void)
{
	bool now = access(S.off_flag, F_OK) == 0;
	if (now == S.paused)
		return;
	S.paused = now;
	set_mute_all(want_muted());
	log_msg(S.paused ? "paused" : "resumed");
}

static void on_inotify(void *data, int fd, uint32_t mask)
{
	char buf[4096] __attribute__((aligned(__alignof__(struct inotify_event))));
	ssize_t n;
	while ((n = read(fd, buf, sizeof(buf))) > 0) {
		for (char *p = buf; p < buf + n;) {
			struct inotify_event *e = (struct inotify_event *)p;
			if (e->wd == S.wd_input && e->len)
				device_try(e->name);   /* new node, or udev just granted access (attrib) */
			else if (e->wd == S.wd_runtime && e->len && strcmp(e->name, "ptt-off") == 0)
				update_paused();
			p += sizeof(*e) + e->len;
		}
	}
}

static void on_signal(void *data, int sig)
{
	pw_main_loop_quit(S.main);
}

static int parse_key(const char *name)
{
	for (size_t i = 0; i < SPA_N_ELEMENTS(KEYS); i++)
		if (strcmp(KEYS[i].name, name) == 0)
			return KEYS[i].code;
	char *end;
	long v = strtol(name, &end, 0);   /* or a raw code */
	return (*name && !*end && v > 0 && v <= KEY_MAX) ? (int)v : -1;
}

int main(int argc, char **argv)
{
	setvbuf(stdout, NULL, _IOLBF, 0);
	/* block SIGTERM/SIGINT before PipeWire starts its threads: they inherit the mask, so the
	 * signal reaches the main loop (signalfd) and the exit path unmutes, instead of killing the
	 * process from another thread */
	sigset_t sigs;
	sigemptyset(&sigs);
	sigaddset(&sigs, SIGTERM);
	sigaddset(&sigs, SIGINT);
	pthread_sigmask(SIG_BLOCK, &sigs, NULL);
	const char *key = getenv("PTT_KEY");
	S.key_name = key && *key ? key : "BTN_SIDE";
	S.key = parse_key(S.key_name);
	if (S.key < 0) {
		fprintf(stderr, "unknown PTT_KEY: %s\n", S.key_name);
		return 1;
	}
	const char *apps = getenv("PTT_APPS");
	char *list = strdup(apps && *apps ? apps : "discord,vesktop");
	char applog[256] = "";
	for (char *tok = strtok(list, ","); tok && S.n_apps < MAX_APPS; tok = strtok(NULL, ",")) {
		while (*tok == ' ')
			tok++;
		if (!*tok)
			continue;
		S.apps[S.n_apps++] = tok;
		size_t n = strlen(applog);
		snprintf(applog + n, sizeof(applog) - n, "%s'%s'", n ? ", " : "", tok);
	}
	const char *rt = getenv("XDG_RUNTIME_DIR");
	if (!rt) {
		fprintf(stderr, "XDG_RUNTIME_DIR not set\n");
		return 1;
	}
	snprintf(S.off_flag, sizeof(S.off_flag), "%s/ptt-off", rt);
	for (int i = 0; i < MAX_DEVICES; i++)
		S.devices[i].fd = -1;
	spa_list_init(&S.streams);

	pw_init(&argc, &argv);
	S.main = pw_main_loop_new(NULL);
	S.loop = pw_main_loop_get_loop(S.main);
	S.context = pw_context_new(S.loop, NULL, 0);
	pw_loop_add_signal(S.loop, SIGTERM, on_signal, NULL);
	pw_loop_add_signal(S.loop, SIGINT, on_signal, NULL);
	S.retry = pw_loop_add_timer(S.loop, on_retry, NULL);

	S.inotify = inotify_init1(IN_NONBLOCK | IN_CLOEXEC);
	S.wd_input = inotify_add_watch(S.inotify, "/dev/input", IN_CREATE | IN_ATTRIB);
	S.wd_runtime = inotify_add_watch(S.inotify, rt, IN_CREATE | IN_DELETE | IN_MOVED_TO | IN_MOVED_FROM);
	pw_loop_add_io(S.loop, S.inotify, SPA_IO_IN, false, on_inotify, NULL);

	S.paused = access(S.off_flag, F_OK) == 0;
	log_msg("push-to-talk on %s for apps matching [%s]", S.key_name, applog);
	scan_devices();
	pw_connect();

	pw_main_loop_run(S.main);

	/* stopped (logout, systemctl stop/disable): never leave the app's mic muted behind */
	if (S.core) {
		set_mute_all(false);
		S.exiting = true;
		S.sync_seq = pw_core_sync(S.core, PW_ID_CORE, 0);
		pw_main_loop_run(S.main);   /* until the server has processed it (core_done) */
	}
	pw_disconnect();
	pw_context_destroy(S.context);
	pw_main_loop_destroy(S.main);
	pw_deinit();
	free(list);
	return 0;
}
