export const parseLink: (uri: string) => string;
export const start: (tunFd: number, uri: string, enableStreams?: boolean) => string;
export const stop: () => string;
export const status: () => string;
export const probe: () => Promise<string>;
