import { Link, useNavigate } from 'react-router-dom';
import ReactMarkdown from 'react-markdown';
import type { Components } from 'react-markdown';
import remarkGfm from 'remark-gfm';
import { ArrowLeft } from 'lucide-react';
import privacyMarkdown from '../legal/privacy.md?raw';
import termsMarkdown from '../legal/terms.md?raw';

// Public legal pages (issue #97). Routed outside RoleRoute, so this component
// must not touch auth state: it renders identically logged in or logged out.
//
// The body of each page lives in src/legal/*.md -- one file per page, swapped
// for the approved text without touching this component.

type LegalDoc = 'privacy' | 'terms';

const SOURCES: Record<LegalDoc, string> = {
  privacy: privacyMarkdown,
  terms: termsMarkdown,
};

const LINKS: Record<LegalDoc, { to: string; label: string }> = {
  privacy: { to: '/privacy', label: 'Privacy Policy' },
  terms: { to: '/terms', label: 'Terms of Use' },
};

// Semantic tokens only (see scripts/check-theme.mjs): no raw palette colours.
const components: Components = {
  h1: ({ children }) => (
    <h1 className="text-3xl font-bold tracking-tight text-text mt-1 mb-5">{children}</h1>
  ),
  h2: ({ children }) => (
    <h2 className="text-xl font-semibold text-text mt-9 mb-3 pb-2 border-b border-border">
      {children}
    </h2>
  ),
  h3: ({ children }) => (
    <h3 className="text-base font-semibold text-text mt-6 mb-2">{children}</h3>
  ),
  p: ({ children }) => (
    <p className="text-[15px] leading-7 text-text-muted mb-4">{children}</p>
  ),
  ul: ({ children }) => (
    <ul className="list-disc pl-6 mb-4 space-y-1.5 text-[15px] leading-7 text-text-muted [&_li>p]:mb-0">
      {children}
    </ul>
  ),
  ol: ({ children }) => (
    <ol className="list-decimal pl-6 mb-4 space-y-1.5 text-[15px] leading-7 text-text-muted [&_li>p]:mb-0">
      {children}
    </ol>
  ),
  li: ({ children }) => <li className="pl-1">{children}</li>,
  strong: ({ children }) => <strong className="font-semibold text-text">{children}</strong>,
  a: ({ href, children }) => {
    const external = !!href && /^(https?:)?\/\//.test(href);
    return (
      <a
        href={href}
        className="font-medium text-link underline underline-offset-2 transition hover:text-link"
        {...(external ? { target: '_blank', rel: 'noreferrer noopener' } : {})}
      >
        {children}
      </a>
    );
  },
  blockquote: ({ children }) => (
    <blockquote className="border-l-4 border-warning bg-warning-bg text-warning-text rounded-r-lg px-4 py-3 mb-6 text-sm leading-6 [&_p]:mb-0">
      {children}
    </blockquote>
  ),
  hr: () => <hr className="my-8 border-t border-border" />,
  code: ({ children }) => (
    <code className="px-1.5 py-0.5 rounded bg-surface-muted text-text text-sm">{children}</code>
  ),
  table: ({ children }) => (
    <div className="overflow-x-auto mb-6 border border-border rounded-lg">
      <table className="w-full text-sm text-text-muted border-collapse">{children}</table>
    </div>
  ),
  thead: ({ children }) => <thead className="bg-surface-muted text-text">{children}</thead>,
  th: ({ children }) => (
    <th className="px-3 py-2 text-left font-semibold border-b border-border whitespace-nowrap">
      {children}
    </th>
  ),
  td: ({ children }) => <td className="px-3 py-2 border-b border-border align-top">{children}</td>,
};

interface LegalDocumentProps {
  doc: LegalDoc;
}

export function LegalDocument({ doc }: LegalDocumentProps) {
  const navigate = useNavigate();
  const other = doc === 'privacy' ? LINKS.terms : LINKS.privacy;

  return (
    <div className="min-h-screen bg-bg flex flex-col">
      {/* grow + flex-col so the cross-links pin to the bottom of the screen
          on a tall viewport instead of floating up under the article. */}
      <div className="mx-auto w-full max-w-3xl px-4 py-8 sm:py-12 grow flex flex-col">
        {/* Minimal header: enough to get back into the app without needing auth. */}
        <div className="flex items-center justify-between gap-4 mb-6">
          <Link
            to="/"
            className="text-lg font-bold text-text transition hover:text-primary"
            aria-label="vMTB home"
          >
            vMTB
          </Link>
          <div className="flex items-center gap-4 text-sm">
            <Link to={other.to} className="font-medium text-link transition">
              {other.label}
            </Link>
            {window.history.length > 1 && (
              <button
                type="button"
                onClick={() => navigate(-1)}
                className="flex items-center gap-1.5 font-medium text-text-muted transition hover:text-text"
              >
                <ArrowLeft className="w-4 h-4" />
                <span>Go back</span>
              </button>
            )}
          </div>
        </div>

        <article className="bg-surface rounded-2xl shadow-sm border border-border p-5 sm:p-10">
          <p className="text-xs font-semibold uppercase tracking-wider text-text-subtle mb-4">
            Legal
          </p>
          <ReactMarkdown remarkPlugins={[remarkGfm]} components={components}>
            {SOURCES[doc]}
          </ReactMarkdown>
        </article>

        {/* Same links as the in-app footer, so a logged-out reader can always
            reach the other document from here. */}
        <div className="mt-auto pt-6 flex items-center justify-center gap-4 text-sm text-text-muted">
          <Link to={LINKS.privacy.to} className="font-medium text-link transition">
            {LINKS.privacy.label}
          </Link>
          <span aria-hidden="true">·</span>
          <Link to={LINKS.terms.to} className="font-medium text-link transition">
            {LINKS.terms.label}
          </Link>
        </div>
      </div>
    </div>
  );
}
