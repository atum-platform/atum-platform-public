import { beginAdminSignIn } from "./actions";

export const dynamic = "force-dynamic";

export default async function AdminSignInPage({
  searchParams,
}: {
  searchParams: Promise<{ error?: string }>;
}) {
  const error = (await searchParams).error === "unavailable";
  return (
    <main className="flex min-h-dvh items-center justify-center bg-desk px-4 py-10 text-ink">
      <section className="w-full max-w-md rounded-2xl border border-line bg-card p-6 shadow-[var(--shadow-card)] sm:p-8">
        <p className="text-xs font-semibold uppercase tracking-widest text-ink-muted">Atum owner</p>
        <h1 className="mt-2 text-2xl font-semibold">Mission control</h1>
        <p className="mt-3 text-sm leading-6 text-ink-muted">
          Sign in with either allow-listed Atum account. Access is checked again whenever the dashboard loads.
        </p>
        {error ? (
          <p className="mt-4 rounded-xl bg-panel p-3 text-sm" role="alert">
            Sign-in is unavailable or this account is not permitted.
          </p>
        ) : null}
        <form action={beginAdminSignIn} className="mt-6">
          <button className="inline-flex min-h-11 w-full items-center justify-center rounded-xl bg-ink px-4 py-3 text-sm font-semibold text-card hover:bg-ink-deep focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2">
            Continue with Atum
          </button>
        </form>
      </section>
    </main>
  );
}
