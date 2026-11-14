/// <reference types="vite/client" />

/**
 * `?url` imports return the emitted asset's URL rather than its contents — how the 1.5 MB alg
 * database is referenced without bundling it.
 */
declare module '*?url' {
  const url: string;
  export default url;
}
