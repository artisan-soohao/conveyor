export type ReviewState = boolean | null

declare module 'claude-code' {
  interface PluginState {
    'conveyor': { isOn: ReviewState }
  }
}
