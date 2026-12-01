import { Component, type ReactNode } from 'react'

/** Shows a message and a reload button instead of a blank page when what it wraps fails to render. */
export class ErrorBoundary extends Component<{ children: ReactNode }, { failed: boolean }> {
  state = { failed: false }

  static getDerivedStateFromError() {
    return { failed: true }
  }

  render() {
    if (!this.state.failed) return this.props.children
    return (
      <div className="notice notice-error" role="alert">
        <span>Something went wrong while showing this page.</span>
        <button type="button" className="btn btn-secondary btn-sm" onClick={() => location.reload()}>Reload</button>
        <a className="btn btn-secondary btn-sm" href="/app">Go to vaults</a>
      </div>
    )
  }
}
