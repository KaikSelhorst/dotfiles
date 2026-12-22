/* polkit-agent: polkit authentication agent that asks for the password in fuzzel.
 *
 * Started by niri (spawn-at-startup). When an app needs admin rights (systemctl, a GUI asking
 * for root...), polkit calls this agent; it opens fuzzel in password mode, in the theme's
 * colors, with the request's text. Escape cancels; a wrong password asks again (up to 3 tries).
 * The password is asked for before PAM starts, so cancelling never counts as a failed login
 * (pam_faillock: 3 real failures lock the account for 10 minutes, sudo and swaylock included).
 *
 * A PolkitAgentListener (like polkit-gnome) registered for the user's session; the password is
 * checked by libpolkit-agent (PolkitAgentSession), i.e. polkit's own setuid helper and PAM: it
 * never leaves this process except to that helper. Built by setup.sh (gcc, polkit-agent-1).
 */
#define POLKIT_AGENT_I_KNOW_API_IS_SUBJECT_TO_CHANGE
#include <glib-unix.h>
#include <gio/gio.h>
#include <polkitagent/polkitagent.h>
#include <signal.h>
#include <string.h>
#include <unistd.h>

#define OBJECT_PATH "/org/archinstall/PolkitAgent"
#define TRIES 3

typedef enum { ASK_PASSWORD, ASK_PAM } AskMode;

typedef struct {
	int refs;
	GTask *task;
	GCancellable *cancellable;
	gulong cancel_id;
	char *message, *cookie, *user, *note, *password;
	PolkitIdentity *identity;
	PolkitAgentSession *session;
	GPtrArray *old_sessions;   /* unreffed with the request, never inside their own signals */
	GSubprocess *fuzzel;
	AskMode mode;
	int tries;
	gboolean done;
} Request;

static void request_start(Request *r);
static void request_cancel(Request *r);
static void session_connect(Request *r);

static void log_msg(const char *fmt, ...) G_GNUC_PRINTF(1, 2);
static void log_msg(const char *fmt, ...)
{
	va_list ap;
	va_start(ap, fmt);
	char *s = g_strdup_vprintf(fmt, ap);
	va_end(ap);
	g_printerr("polkit-agent: %s\n", s);
	g_free(s);
}

static void wipe(char **s)
{
	if (*s) {
		memset(*s, 0, strlen(*s));
		g_free(*s);
		*s = NULL;
	}
}

static Request *request_ref(Request *r) { r->refs++; return r; }

static void request_unref(Request *r)
{
	if (--r->refs > 0)
		return;
	wipe(&r->password);
	g_free(r->message);
	g_free(r->cookie);
	g_free(r->user);
	g_free(r->note);
	g_clear_object(&r->identity);
	g_clear_object(&r->session);
	g_ptr_array_unref(r->old_sessions);
	g_clear_object(&r->fuzzel);
	g_clear_object(&r->cancellable);
	g_clear_object(&r->task);
	g_free(r);
}

static void set_note(Request *r, const char *text)
{
	g_free(r->note);
	r->note = g_strstrip(g_strdup(text ? text : ""));
}

static void drop_session(Request *r)
{
	if (r->session) {
		g_signal_handlers_disconnect_by_data(r->session, r);
		g_ptr_array_add(r->old_sessions, r->session);
		r->session = NULL;
	}
}

static void request_finish(Request *r, gboolean cancelled)
{
	if (r->done)
		return;
	r->done = TRUE;
	wipe(&r->password);
	if (r->cancel_id) {
		/* from an idle callback, never from inside the cancelled handler itself */
		g_cancellable_disconnect(r->cancellable, r->cancel_id);
		r->cancel_id = 0;
	}
	if (cancelled)
		g_task_return_new_error(r->task, POLKIT_ERROR, POLKIT_ERROR_CANCELLED,
					"authentication cancelled");
	else
		g_task_return_boolean(r->task, TRUE);
	request_unref(r);   /* the reference held while the request is open */
}

/* ---- fuzzel ---- */

static void on_answer(GObject *src, GAsyncResult *res, gpointer data)
{
	Request *r = data;
	GSubprocess *proc = G_SUBPROCESS(src);
	char *out = NULL;
	gboolean ok = g_subprocess_communicate_utf8_finish(proc, res, &out, NULL, NULL);
	if (r->fuzzel == proc)
		g_clear_object(&r->fuzzel);
	if (!r->done) {
		if (!ok || !g_subprocess_get_successful(proc) || !out) {   /* Escape / closed */
			request_cancel(r);
		} else {
			size_t n = strlen(out);
			if (n && out[n - 1] == '\n')
				out[n - 1] = '\0';
			if (r->mode == ASK_PASSWORD) {
				/* PAM starts only now, with the password already typed */
				wipe(&r->password);
				r->password = g_strdup(out);
				set_note(r, "");
				drop_session(r);
				r->session = polkit_agent_session_new(r->identity, r->cookie);
				session_connect(r);
				polkit_agent_session_initiate(r->session);
			} else if (r->session) {
				polkit_agent_session_response(r->session, out);
			}
		}
	}
	if (out) {
		memset(out, 0, strlen(out));
		g_free(out);
	}
	request_unref(r);   /* the reference held by the pending fuzzel */
}

static void ask(Request *r, gboolean echo_on, AskMode mode)
{
	r->mode = mode;
	char *header = (r->note && *r->note) ? g_strdup_printf("%s | %s", r->note, r->message)
					     : g_strdup(r->message);
	char *prompt = g_strdup_printf("--prompt-only=%s password › ", r->user);
	char *mesg = g_strdup_printf("--mesg=%s", header);
	/* --prompt-only: no list, no stdin; --mesg: the request's text above the input */
	const char *argv[] = {"fuzzel", "--dmenu", "--width=60", prompt, mesg, "--mesg-mode=wrap",
			      echo_on ? NULL : "--password", NULL};
	GError *err = NULL;
	r->fuzzel = g_subprocess_newv(argv, G_SUBPROCESS_FLAGS_STDIN_PIPE |
				      G_SUBPROCESS_FLAGS_STDOUT_PIPE, &err);
	g_free(header);
	g_free(prompt);
	g_free(mesg);
	if (!r->fuzzel) {
		log_msg("cannot start fuzzel: %s", err->message);
		g_error_free(err);
		request_cancel(r);
		return;
	}
	g_subprocess_communicate_utf8_async(r->fuzzel, "", NULL, on_answer, request_ref(r));
}

/* ---- PAM conversation (PolkitAgentSession) ---- */

static void on_request(PolkitAgentSession *s, const char *prompt, gboolean echo_on, gpointer data)
{
	Request *r = data;
	if (s != r->session || r->done)
		return;
	if (r->password && !echo_on) {   /* PAM's password question */
		char *pw = r->password;
		r->password = NULL;
		polkit_agent_session_response(s, pw);
		memset(pw, 0, strlen(pw));
		g_free(pw);
	} else {                         /* anything else PAM asks: ask the user */
		char *p = g_strstrip(g_strdup(prompt));
		size_t n = strlen(p);
		if (n && p[n - 1] == ':')
			p[n - 1] = '\0';
		set_note(r, p);
		g_free(p);
		ask(r, echo_on, ASK_PAM);
	}
}

static void on_show(PolkitAgentSession *s, const char *text, gpointer data)
{
	set_note(data, text);
}

static void on_completed(PolkitAgentSession *s, gboolean gained, gpointer data)
{
	Request *r = data;
	if (r->done || s != r->session)
		return;
	drop_session(r);
	wipe(&r->password);
	if (gained) {
		request_finish(r, FALSE);
	} else if (r->tries < TRIES) {
		set_note(r, "wrong password, try again");
		request_start(r);
	} else {
		request_cancel(r);
	}
}

static void session_connect(Request *r)
{
	g_signal_connect(r->session, "request", G_CALLBACK(on_request), r);
	g_signal_connect(r->session, "show-error", G_CALLBACK(on_show), r);
	g_signal_connect(r->session, "show-info", G_CALLBACK(on_show), r);
	g_signal_connect(r->session, "completed", G_CALLBACK(on_completed), r);
}

static void request_start(Request *r)
{
	r->tries++;
	ask(r, FALSE, ASK_PASSWORD);
}

static void request_cancel(Request *r)
{
	if (r->done)
		return;
	request_ref(r);
	/* finish first: cancelling the session emits "completed" (not gained) at once, which must
	 * not count as a wrong password and prompt again */
	PolkitAgentSession *s = r->session;
	if (s)
		g_object_ref(s);
	drop_session(r);
	request_finish(r, TRUE);
	if (r->fuzzel)
		g_subprocess_force_exit(r->fuzzel);
	if (s) {
		polkit_agent_session_cancel(s);
		g_ptr_array_add(r->old_sessions, s);
	}
	request_unref(r);
}

static gboolean cancel_idle(gpointer data)
{
	request_cancel(data);
	request_unref(data);
	return G_SOURCE_REMOVE;
}

static void on_cancelled(GCancellable *c, gpointer data)
{
	/* polkit withdrew the request (CancelAuthentication, caller gone): close the prompt */
	g_idle_add(cancel_idle, request_ref(data));
}

/* ---- the listener ---- */

typedef struct { PolkitAgentListener parent; } Agent;
typedef struct { PolkitAgentListenerClass parent_class; } AgentClass;
static GType agent_get_type(void);
G_DEFINE_TYPE(Agent, agent, POLKIT_AGENT_TYPE_LISTENER)

/* the user's own account when polkit offers it, else the first admin (wheel) account */
static PolkitIdentity *pick_identity(GList *identities)
{
	PolkitIdentity *first = NULL;
	for (GList *l = identities; l; l = l->next) {
		if (!POLKIT_IS_UNIX_USER(l->data))
			continue;
		if (polkit_unix_user_get_uid(POLKIT_UNIX_USER(l->data)) == (gint)getuid())
			return l->data;
		if (!first)
			first = l->data;
	}
	return first;
}

static void initiate_authentication(PolkitAgentListener *listener, const gchar *action_id,
				    const gchar *message, const gchar *icon_name,
				    PolkitDetails *details, const gchar *cookie, GList *identities,
				    GCancellable *cancellable, GAsyncReadyCallback callback,
				    gpointer user_data)
{
	GTask *task = g_task_new(listener, cancellable, callback, user_data);
	PolkitIdentity *id = pick_identity(identities);
	if (!id) {
		g_task_return_new_error(task, POLKIT_ERROR, POLKIT_ERROR_FAILED,
					"no unix-user identity offered");
		g_object_unref(task);
		return;
	}
	Request *r = g_new0(Request, 1);
	r->refs = 1;   /* held while open, dropped by request_finish */
	r->task = task;
	r->message = g_strdup(message);
	r->cookie = g_strdup(cookie);
	r->identity = g_object_ref(id);
	r->old_sessions = g_ptr_array_new_with_free_func(g_object_unref);
	const char *name = polkit_unix_user_get_name(POLKIT_UNIX_USER(id));
	r->user = name ? g_strdup(name)
		       : g_strdup_printf("%d", polkit_unix_user_get_uid(POLKIT_UNIX_USER(id)));
	set_note(r, "");
	if (cancellable) {
		r->cancellable = g_object_ref(cancellable);
		r->cancel_id = g_cancellable_connect(cancellable, G_CALLBACK(on_cancelled), r, NULL);
	}
	if (!r->done)
		request_start(r);
}

static gboolean initiate_authentication_finish(PolkitAgentListener *listener, GAsyncResult *res,
					       GError **error)
{
	return g_task_propagate_boolean(G_TASK(res), error);
}

static void agent_init(Agent *a) {}

static void agent_class_init(AgentClass *c)
{
	PolkitAgentListenerClass *l = POLKIT_AGENT_LISTENER_CLASS(c);
	l->initiate_authentication = initiate_authentication;
	l->initiate_authentication_finish = initiate_authentication_finish;
}

static gboolean on_signal(gpointer loop)
{
	g_main_loop_quit(loop);
	return G_SOURCE_REMOVE;
}

int main(void)
{
	GMainLoop *loop = g_main_loop_new(NULL, FALSE);
	g_unix_signal_add(SIGINT, on_signal, loop);
	g_unix_signal_add(SIGTERM, on_signal, loop);
	GError *err = NULL;
	/* the user's graphical session (niri runs as a user service, outside the logind session
	 * scope: polkit maps the process to the user's display session) */
	PolkitSubject *subject = polkit_unix_session_new_for_process_sync(getpid(), NULL, &err);
	if (!subject) {
		log_msg("cannot register with polkit: %s", err->message);
		return 1;
	}
	PolkitAgentListener *agent = g_object_new(agent_get_type(), NULL);
	gpointer handle = polkit_agent_listener_register(agent, POLKIT_AGENT_REGISTER_FLAGS_NONE,
							 subject, OBJECT_PATH, NULL, &err);
	if (!handle) {
		log_msg("cannot register with polkit: %s", err->message);
		return 1;
	}
	log_msg("registered for session %s",
		polkit_unix_session_get_session_id(POLKIT_UNIX_SESSION(subject)));
	g_main_loop_run(loop);
	polkit_agent_listener_unregister(handle);
	g_object_unref(agent);
	g_object_unref(subject);
	g_main_loop_unref(loop);
	return 0;
}
