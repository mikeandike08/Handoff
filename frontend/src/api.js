// Thin wrapper around the documented Handoff API (see the root README).
// Every error is turned into an ApiError carrying the backend's `message`.

export class ApiError extends Error {
  constructor(message, status) {
    super(message);
    this.status = status;
  }
}

export const UNREACHABLE = "Can't reach Handoff on this machine";

async function request(path, options = {}) {
  let res;
  try {
    res = await fetch(`/api${path}`, options);
  } catch {
    throw new ApiError(UNREACHABLE, 0);
  }
  // The dev proxy answers 502/504 itself when the backend isn't running
  if ((res.status === 502 || res.status === 504) && !res.headers.get('content-type')?.includes('json')) {
    throw new ApiError(UNREACHABLE, 0);
  }
  const text = await res.text();
  let body = null;
  if (text) {
    try {
      body = JSON.parse(text);
    } catch {
      body = null;
    }
  }
  if (!res.ok) {
    throw new ApiError(body?.message || `Request failed (HTTP ${res.status})`, res.status);
  }
  return body;
}

const postJson = (body) => ({
  method: 'POST',
  headers: { 'Content-Type': 'application/json' },
  body: JSON.stringify(body),
});

export const api = {
  identity: () => request('/identity'),
  devices: () => request('/devices').then((b) => b?.data ?? []),
  incoming: () => request('/transfer/incoming').then((b) => b?.data ?? []),
  status: (id) => request(`/transfer/${id}/status`),
  respond: (id, accepted) => request(`/transfer/${id}/respond`, postJson({ accepted })),
  startFile: (deviceId, fileName, fileSize) =>
    request('/transfer/start', postJson({ deviceId, fileName, fileSize })),
  startText: (deviceId, text) => request('/transfer/start-text', postJson({ deviceId, text })),

  // Uses XHR instead of fetch so we get upload progress. The backend only answers once the
  // whole transfer to the peer is done, so callers poll /status alongside this.
  sendFile: (id, file, onUploadProgress) =>
    new Promise((resolve, reject) => {
      const xhr = new XMLHttpRequest();
      xhr.open('POST', `/api/transfer/${id}/send`);
      xhr.upload.onprogress = (e) => {
        if (e.lengthComputable) onUploadProgress?.((e.loaded / e.total) * 100);
      };
      xhr.onload = () => {
        if (xhr.status >= 200 && xhr.status < 300) {
          resolve();
          return;
        }
        let message = null;
        try {
          message = JSON.parse(xhr.responseText).message;
        } catch {
          message = null;
        }
        reject(new ApiError(message || `Upload failed (HTTP ${xhr.status})`, xhr.status));
      };
      xhr.onerror = () => reject(new ApiError(UNREACHABLE, 0));
      const form = new FormData();
      form.append('file', file, file.name);
      xhr.send(form);
    }),
};

export const MAX_FILE_BYTES = 10 * 1024 ** 3;
export const MAX_TEXT_BYTES = 1024 * 1024;

export const FINISHED = ['COMPLETE', 'DECLINED', 'EXPIRED', 'FAILED'];

export const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
