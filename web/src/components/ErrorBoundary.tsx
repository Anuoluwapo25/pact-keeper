import { Component, type ErrorInfo, type ReactNode } from 'react'

/** Retries this many times, a few seconds apart, before showing the error: a page opened right after a transaction
 *  can render once from a half-updated chain read (an RPC node a block behind) and is fine on the next read. */
const RETRIES = 3

/** Shows a message and a reload button instead of a blank page when what it wraps fails to render. */
export class ErrorBoundary extends Component<{ children: ReactNode }, { failed: boolean; tries: number }> {
  state = { failed: false, tries: 0 }
  private timer?: ReturnType<typeof setTimeout>

  static getDerivedStateFromError() {
    return { failed: true }
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error('Page failed to render:', error, info.componentStack)
    if (this.state.tries < RETRIES) {
      this.timer = setTimeout(() => this.setState((s) => ({ failed: false, tries: s.tries + 1 })), 3000)
    }
  }

  componentWillUnmount() {
    clearTimeout(this.timer)
  }

  render() {
    if (!this.state.failed) return this.props.children
    if (this.state.tries < RETRIES) {
      return <div className="notice" role="status"><span>Loading the latest data…</span></div>
    }
    return (
      <div className="notice notice-error" role="alert">
        <span>Something went wrong while showing this page.</span>
        <button type="button" className="btn btn-secondary btn-sm" onClick={() => location.reload()}>Reload</button>
        <a className="btn btn-secondary btn-sm" href="/app">Go to vaults</a>
      </div>
    )
  }
}
