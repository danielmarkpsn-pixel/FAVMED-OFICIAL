(() => {
  "use strict";
  const SUPABASE_URL = "https://qzjkoyqmjueosevzhxqa.supabase.co";
  const SUPABASE_PUBLISHABLE_KEY = "sb_publishable_jtcdZj5GJlxsbjUzKlLoFQ_u2IqjtuS";
  if (!window.supabase || typeof window.supabase.createClient !== "function") {
    throw new Error("Biblioteca de conexão com o Supabase não foi carregada.");
  }
  const client = window.supabase.createClient(SUPABASE_URL, SUPABASE_PUBLISHABLE_KEY, {
    auth: { persistSession: true, autoRefreshToken: true, detectSessionInUrl: true }
  });
  // The public waiting-room queue is fetched through the same-origin API,
  // which applies a short-lived Redis cache and falls back to Supabase.
  let queueVersion = 0;
  let lastQueueSnapshot = null;
  // Version represented by lastQueueSnapshot, distinct from the highest event/write seen.
  let lastQueueSnapshotVersion = 0;
  const localQueueWriteVersions = new Set();
  let queueReadSequence = 0;
  let queueSnapshotNeedsRefresh = false;
  let queueWritesInProgress = 0;
  let pendingQueueChangeCallback = null;
  const deferredQueueVersions = new Set();
  let deferredQueueChange = false;
  let deferredQueueUnknownVersion = false;
  let currentProfile = null;
  let resolveAuth;
  let writeChain = Promise.resolve();
  let queuedWriteOriginSnapshot = null;
  let queuedWriteWorkingSnapshot = null;
  let queuedWriteEnqueuedSnapshot = null;
  let queuedWritesFailed = false;
  // Throttle conflict diagnostics; never include patient identifiers or personal data.
  let lastQueueConflictDiagnosticAt = 0;
  const signedUrlCache = new Map();
  const authReady = new Promise(resolve => { resolveAuth = resolve; });

  function localDay() {
    const now = new Date();
    return [now.getFullYear(), String(now.getMonth() + 1).padStart(2, "0"), String(now.getDate()).padStart(2, "0")].join("-");
  }
  function safeSegment(value) {
    return String(value || "arquivo").normalize("NFKD").replace(/[\u0300-\u036f]/g, "")
      .replace(/[^a-zA-Z0-9._-]/g, "_").slice(-110) || "arquivo";
  }
  async function rpc(name, args) {
    const result = await client.rpc(name, args || {});
    if (result.error) {
      const message = result.error.message || "Falha de comunicação com o Supabase.";
      if (/QUEUE_BUSY/.test(message)) {
        const busy = new Error("A fila está recebendo muitas atualizações simultâneas. Aguarde um instante.");
        busy.code = "QUEUE_BUSY";
        throw busy;
      }
      if (result.error.code === "40001" || /QUEUE_CONFLICT/.test(message)) {
        const conflict = new Error("A fila foi atualizada em outro dispositivo. Atualize a tela antes de salvar novamente.");
        conflict.code = "QUEUE_CONFLICT";
        throw conflict;
      }
      const error = new Error(message);
      error.code = result.error.code || "";
      throw error;
    }
    return result.data;
  }
  function isMissingRpc(error) {
    return !!error && (
      error.code === "PGRST202" ||
      error.code === "42883" ||
      /could not find the function|function .* does not exist|schema cache.*function/i.test(error.message || "")
    );
  }
  async function rpcQueueWrite(args) {
    let attempt = 0;
    while (true) {
      try {
        return await rpc("favmed_update_queue_patients", args);
      } catch (error) {
        const busy = !!error && (error.code === "QUEUE_BUSY" || error.code === "55P03" || /QUEUE_BUSY/.test(error.message || ""));
        if (!busy) throw error;
        if (attempt >= 6) {
          const retryError = new Error("A fila está recebendo muitas atualizações simultâneas. Tente novamente em alguns segundos.");
          retryError.code = "QUEUE_BUSY";
          throw retryError;
        }
        const delay = Math.min(900, 120 * Math.pow(2, attempt)) + Math.floor(Math.random() * 120);
        attempt += 1;
        await new Promise(resolve => setTimeout(resolve, delay));
      }
    }
  }

  function rememberLocalQueueVersion(version) {
    const value = Number(version);
    if (!Number.isFinite(value) || value <= 0) return;
    localQueueWriteVersions.add(value);
    // Bound memory if a Realtime event is delayed or dropped.
    while (localQueueWriteVersions.size > 64) {
      localQueueWriteVersions.delete(localQueueWriteVersions.values().next().value);
    }
  }
  function cloneQueueSnapshot(queue) {
    return (Array.isArray(queue) ? queue : []).map(patient => {
      const copy = JSON.parse(JSON.stringify(patient));
      if (copy && copy.document && copy.document.path) delete copy.document.url;
      return copy;
    });
  }

  async function createSignedUrl(bucket, path) {
    const key = bucket + ":" + path;
    const cached = signedUrlCache.get(key);
    if (cached && cached.expiresAt > Date.now()) return cached.url;
    const { data, error } = await client.storage.from(bucket).createSignedUrl(path, 3600);
    if (error) throw error;
    const url = data && data.signedUrl;
    if (!url) throw new Error("Não foi possível gerar o link seguro do arquivo.");
    signedUrlCache.set(key, { url, expiresAt: Date.now() + 3300000 });
    return url;
  }
  async function createSignedUrls(bucket, paths) {
    const uniquePaths = Array.from(new Set((paths || []).filter(path => typeof path === "string" && path)));
    const urls = new Map();
    const missing = [];
    for (const path of uniquePaths) {
      const cached = signedUrlCache.get(bucket + ":" + path);
      if (cached && cached.expiresAt > Date.now()) urls.set(path, cached.url);
      else missing.push(path);
    }
    if (missing.length) {
      const { data, error } = await client.storage.from(bucket).createSignedUrls(missing, 3600);
      if (error) throw error;
      for (const item of data || []) {
        if (!item || !item.path || !item.signedUrl) continue;
        const url = item.signedUrl;
        signedUrlCache.set(bucket + ":" + item.path, { url, expiresAt: Date.now() + 3300000 });
        urls.set(item.path, url);
      }
    }
    return urls;
  }

  async function uploadResumable(bucket, path, file, onProgress) {
    if (!window.tus || typeof window.tus.Upload !== "function") {
      throw new Error("O módulo de envio de arquivos grandes não foi carregado. Atualize a página.");
    }
    const { data, error } = await client.auth.getSession();
    if (error) throw error;
    if (!data || !data.session) throw new Error("Sua sessão expirou. Entre novamente.");
    return await new Promise((resolve, reject) => {
      const upload = new window.tus.Upload(file, {
        endpoint: "https://qzjkoyqmjueosevzhxqa.storage.supabase.co/storage/v1/upload/resumable",
        retryDelays: [0, 3000, 5000, 10000, 20000],
        headers: {
          authorization: "Bearer " + data.session.access_token,
          apikey: SUPABASE_PUBLISHABLE_KEY,
        },
        uploadDataDuringCreation: true,
        removeFingerprintOnSuccess: true,
        chunkSize: 6 * 1024 * 1024,
        fingerprint: () => Promise.resolve(bucket + ":" + path),
        metadata: {
          bucketName: bucket,
          objectName: path,
          contentType: file.type || "application/octet-stream",
          cacheControl: "3600",
          metadata: JSON.stringify({ originalName: file.name })
        },
        onError: reject,
        onProgress(bytesUploaded, bytesTotal) {
          if (typeof onProgress === "function") onProgress(Math.floor(bytesUploaded / bytesTotal * 100));
        },
        onSuccess: resolve
      });
      upload.findPreviousUploads().then(previous => {
        if (previous.length) upload.resumeFromPreviousUpload(previous[0]);
        upload.start();
      }).catch(reject);
    });
  }

  // Rebase queued UI snapshots onto the result of earlier writes from this page.
  // Only fields changed by the user action are applied; untouched fields stay intact.
  function applyQueueIntent(baseQueue, targetQueue, currentQueue) {
    function indexQueue(queue, label) {
      const indexed = new Map();
      for (const patient of Array.isArray(queue) ? queue : []) {
        const id = String(patient && patient.id || "");
        if (!id || indexed.has(id)) throw new Error(label + " contém identificadores inválidos ou duplicados.");
        indexed.set(id, patient);
      }
      return indexed;
    }
    const base = indexQueue(baseQueue, "A fila-base");
    const target = indexQueue(targetQueue, "A fila enviada");
    const next = indexQueue(cloneQueueSnapshot(currentQueue), "A fila pendente");
    for (const id of new Set([...base.keys(), ...target.keys()])) {
      if (!id) throw new Error("A fila contém um paciente sem identificador.");
      const before = base.get(id) || null;
      const desired = target.get(id) || null;
      const current = next.get(id) || null;
      if (!before && desired) {
        // A second queued action may edit a patient that the first queued action added.
        if (!current || JSON.stringify(current) !== JSON.stringify(desired)) next.set(id, cloneQueueSnapshot([desired])[0]);
        continue;
      }
      if (before && !desired) {
        if (current) next.delete(id);
        continue;
      }
      if (!before || !desired || !current) {
        if (before && desired && !current) {
          throw new Error("Um paciente foi removido durante as alterações pendentes. Atualize a fila.");
        }
        continue;
      }
      const merged = JSON.parse(JSON.stringify(current));
      const keys = new Set([...Object.keys(before), ...Object.keys(desired)]);
      for (const key of keys) {
        const beforeHas = Object.prototype.hasOwnProperty.call(before, key);
        const desiredHas = Object.prototype.hasOwnProperty.call(desired, key);
        if (beforeHas === desiredHas && (!beforeHas || JSON.stringify(before[key]) === JSON.stringify(desired[key]))) continue;
        if (key === "serviceStates" &&
            (!beforeHas || (before[key] && typeof before[key] === "object" && !Array.isArray(before[key]))) &&
            (!desiredHas || (desired[key] && typeof desired[key] === "object" && !Array.isArray(desired[key]))) &&
            (!Object.prototype.hasOwnProperty.call(current, key) || (current[key] && typeof current[key] === "object" && !Array.isArray(current[key])))) {
          const oldStates = beforeHas ? before[key] : {};
          const newStates = desiredHas ? desired[key] : {};
          const states = Object.assign({}, current[key] || {});
          for (const service of new Set([...Object.keys(oldStates), ...Object.keys(newStates)])) {
            const oldHas = Object.prototype.hasOwnProperty.call(oldStates, service);
            const newHas = Object.prototype.hasOwnProperty.call(newStates, service);
            if (oldHas === newHas && (!oldHas || JSON.stringify(oldStates[service]) === JSON.stringify(newStates[service]))) continue;
            if (newHas) states[service] = JSON.parse(JSON.stringify(newStates[service]));
            else delete states[service];
          }
          if (Object.keys(states).length || desiredHas || Object.prototype.hasOwnProperty.call(current, key)) merged[key] = states;
          else delete merged[key];
        } else if (desiredHas) {
          merged[key] = JSON.parse(JSON.stringify(desired[key]));
        } else {
          delete merged[key];
        }
      }
      next.set(id, merged);
    }
    return Array.from(next.values());
  }

  window.FAVMED_AUTH_READY = authReady;
  window.FAVMED_CLOUD = {
    client,
    get profile() { return currentProfile; },
    resolveAuth(profile) {
      currentProfile = profile;
      resolveAuth(profile);
    },
    subscribeQueueChanges(callback) {
      if (typeof callback !== "function") return null;
      let active = true;
      let channel = null;
      pendingQueueChangeCallback = callback;
      authReady.then(profile => {
        if (!active || !profile || !["master", "recepcao", "profissional"].includes(profile.role)) return;
        channel = client.channel("favmed-queue-staff", { config: { private: true } });
        channel
          .on("broadcast", { event: "queue_changed" }, payload => {
            if (!active) return;
            const rawVersion = payload && (payload.version ?? (payload.payload && payload.payload.version));
            const version = Number(rawVersion);
            if (Number.isFinite(version) && version > 0) {
              // Ignore only a version known to have been committed by this page,
              // or one already represented by the last authoritative read.
              if (localQueueWriteVersions.has(version)) {
                localQueueWriteVersions.delete(version);
                return;
              }
              if (version <= lastQueueSnapshotVersion) return;
            }
            if (queueWritesInProgress > 0) {
              deferredQueueChange = true;
              if (Number.isFinite(version) && version > 0) deferredQueueVersions.add(version);
              else deferredQueueUnknownVersion = true;
              return;
            }
            if (Number.isFinite(version) && version > 0) queueVersion = Math.max(queueVersion, version);
            callback(payload);
          })
          .subscribe();
      }).catch(() => {});
      return () => {
        active = false;
        if (pendingQueueChangeCallback === callback) pendingQueueChangeCallback = null;
        if (channel) void client.removeChannel(channel);
      };
    },
    async readQueue(options) {
      await authReady;
      const publicMode = !!(options && options.publicMode);
      const readSequence = publicMode ? 0 : ++queueReadSequence;
      let data;
      if (publicMode) {
        const response = await fetch("/api/public-queue", {
          method: "GET",
          cache: "no-store",
          credentials: "same-origin"
        });
        if (!response.ok) {
          let message = "Não foi possível carregar as chamadas públicas.";
          try {
            const body = await response.json();
            if (body && body.error) message = body.error;
          } catch (_) {}
          throw new Error(message);
        }
        data = await response.json();
      } else {
        let observedVersion = null;
        try {
          observedVersion = Number(await rpc("favmed_get_queue_version"));
        } catch (error) {
          // Older deployments remain compatible until the version RPC migration is applied.
          if (!isMissingRpc(error)) throw error;
        }
        if (
          Number.isFinite(observedVersion) &&
          Array.isArray(lastQueueSnapshot) &&
          observedVersion === lastQueueSnapshotVersion &&
          queueWritesInProgress === 0 &&
          !queueSnapshotNeedsRefresh
        ) {
          queueVersion = Math.max(queueVersion, observedVersion);
          return cloneQueueSnapshot(lastQueueSnapshot);
        }
        data = await rpc("favmed_get_queue");
      }
      queueVersion = Math.max(queueVersion, Number(data && data.version || 0));
      const queue = Array.isArray(data && data.queue) ? data.queue : [];
      if (!publicMode && readSequence === queueReadSequence && queueWritesInProgress === 0) {
        lastQueueSnapshot = cloneQueueSnapshot(queue);
        lastQueueSnapshotVersion = Number(data && data.version || 0);
        queueSnapshotNeedsRefresh = false;
        for (const version of localQueueWriteVersions) {
          if (version <= lastQueueSnapshotVersion) localQueueWriteVersions.delete(version);
        }
      }
      return queue;
    },
    async writeQueue(queue) {
      const diagnosticCallerStack = new Error("FAVMED queue write caller").stack || "";
      await authReady;
      const snapshot = cloneQueueSnapshot(queue);
      if (!Array.isArray(queuedWriteOriginSnapshot)) {
        if (!Array.isArray(lastQueueSnapshot)) {
          throw new Error("Atualize a fila antes de salvar novamente.");
        }
        queuedWriteOriginSnapshot = cloneQueueSnapshot(lastQueueSnapshot);
        queuedWriteWorkingSnapshot = cloneQueueSnapshot(lastQueueSnapshot);
        queuedWriteEnqueuedSnapshot = cloneQueueSnapshot(lastQueueSnapshot);
        queuedWritesFailed = false;
      }
      // Diff each action against the previous UI snapshot enqueued in this burst.
      // This avoids replaying earlier edits (especially a newly added patient) as new intent.
      const actionBaseSnapshot = cloneQueueSnapshot(queuedWriteEnqueuedSnapshot);
      queuedWriteEnqueuedSnapshot = cloneQueueSnapshot(snapshot);
      queueReadSequence++;
      queueWritesInProgress++;
      const operation = writeChain.then(async () => {
        if (queuedWritesFailed) {
          throw new Error("Uma alteração anterior não foi confirmada. Atualize a fila antes de salvar novamente.");
        }
        if (!Array.isArray(queuedWriteWorkingSnapshot)) {
          throw new Error("Atualize a fila antes de salvar novamente.");
        }
        const expectedSnapshot = cloneQueueSnapshot(queuedWriteWorkingSnapshot);
        const rebasedSnapshot = applyQueueIntent(actionBaseSnapshot, snapshot, expectedSnapshot);
        const before = new Map();
        const after = new Map();
        for (const patient of expectedSnapshot) {
          const id = String(patient && patient.id || "");
          if (!id || before.has(id)) throw new Error("A fila anterior contém identificadores inválidos ou duplicados.");
          before.set(id, patient);
        }
        for (const patient of rebasedSnapshot) {
          const id = String(patient && patient.id || "");
          if (!id || after.has(id)) throw new Error("A fila contém identificadores inválidos ou duplicados.");
          after.set(id, patient);
        }
        const changes = [];
        for (const [id, oldPatient] of before) {
          if (!after.has(id)) changes.push({ id, oldPatient, newPatient: null });
        }
        for (const [id, newPatient] of after) {
          const oldPatient = before.has(id) ? before.get(id) : null;
          if (!oldPatient || JSON.stringify(oldPatient) !== JSON.stringify(newPatient)) {
            changes.push({ id, oldPatient, newPatient });
          }
        }
        try {
          if (changes.length) {
            try {
              // One transaction, one queue version increment and one Realtime event
              // for the complete user action, regardless of the number of patients.
              const data = await rpcQueueWrite({
                p_changes: changes.map(change => ({
                  id: change.id,
                  expected: change.oldPatient,
                  patient: change.newPatient
                }))
              });
              const previousVersion = queueVersion;
              const committedVersion = Number(data && data.version || previousVersion + 1);
              queueVersion = Math.max(queueVersion, committedVersion);
              if (data && data.changed !== false && committedVersion > previousVersion) {
                rememberLocalQueueVersion(committedVersion);
              }
            } catch (error) {
              // Keep compatibility with projects where the batch migration has not
              // yet been installed. Only a missing-function response may fall back.
              if (!isMissingRpc(error)) throw error;
              for (const change of changes) {
                const data = await rpc("favmed_update_queue_patient", {
                  p_patient_id: change.id,
                  p_patient: change.newPatient,
                  p_expected_patient: change.oldPatient
                });
                const previousVersion = queueVersion;
                const committedVersion = Number(data && data.version || previousVersion + 1);
                queueVersion = Math.max(queueVersion, committedVersion);
                if (committedVersion > previousVersion) rememberLocalQueueVersion(committedVersion);
              }
            }
          }
          queuedWriteWorkingSnapshot = rebasedSnapshot;
          // Keep a usable optimistic base during the short authoritative refresh.
          // SQL still validates expected fields and merges disjoint remote edits; a
          // same-field race remains a server-side QUEUE_CONFLICT.
          lastQueueSnapshot = cloneQueueSnapshot(queuedWriteWorkingSnapshot);
          lastQueueSnapshotVersion = queueVersion;
          queueSnapshotNeedsRefresh = true;
          return true;
        } catch (error) {
          if (error && error.code === "QUEUE_CONFLICT") {
            const diagnosticNow = Date.now();
            if (diagnosticNow - lastQueueConflictDiagnosticAt >= 10000) {
              lastQueueConflictDiagnosticAt = diagnosticNow;
              const changedFields = changes.map(change => {
                const beforePatient = change.oldPatient || {};
                const afterPatient = change.newPatient || {};
                const keys = [...new Set([...Object.keys(beforePatient), ...Object.keys(afterPatient)])]
                  .filter(key => JSON.stringify(beforePatient[key]) !== JSON.stringify(afterPatient[key]));
                const beforeStates = beforePatient.serviceStates || {};
                const afterStates = afterPatient.serviceStates || {};
                const serviceStateKeys = [...new Set([...Object.keys(beforeStates), ...Object.keys(afterStates)])]
                  .filter(key => JSON.stringify(beforeStates[key]) !== JSON.stringify(afterStates[key]));
                return { changedFields: keys, serviceStateKeys };
              });
              console.warn("[FAVMED_QUEUE_CONFLICT_SOURCE]", {
                page: window.location.pathname,
                role: currentProfile && currentProfile.role || "unknown",
                changedFields,
                callerStack: diagnosticCallerStack
              });
            }
          }
          queuedWritesFailed = true;
          queueSnapshotNeedsRefresh = true;
          lastQueueSnapshot = null;
          queueReadSequence++;
          throw error;
        }
      });
      writeChain = operation.catch(() => {});
      try {
        return await operation;
      } finally {
        queueWritesInProgress = Math.max(0, queueWritesInProgress - 1);
        if (queueWritesInProgress === 0) {
          queuedWriteOriginSnapshot = null;
          queuedWriteWorkingSnapshot = null;
          queuedWriteEnqueuedSnapshot = null;
          if (queuedWritesFailed) lastQueueSnapshot = null;
          queuedWritesFailed = false;
          // Re-establish an authoritative base before the next user action.
          try { await window.FAVMED_CLOUD.readQueue(); } catch (_) { lastQueueSnapshot = null; }
          if (deferredQueueChange) {
            let shouldRefresh = deferredQueueUnknownVersion;
            let newestDeferredVersion = 0;
            for (const version of deferredQueueVersions) {
              if (localQueueWriteVersions.has(version)) {
                localQueueWriteVersions.delete(version);
              } else if (version > lastQueueSnapshotVersion) {
                shouldRefresh = true;
                newestDeferredVersion = Math.max(newestDeferredVersion, version);
              }
            }
            deferredQueueVersions.clear();
            deferredQueueUnknownVersion = false;
            deferredQueueChange = false;
            if (newestDeferredVersion > 0) queueVersion = Math.max(queueVersion, newestDeferredVersion);
            if (shouldRefresh && typeof pendingQueueChangeCallback === "function") {
              pendingQueueChangeCallback(newestDeferredVersion > 0 ? { version: newestDeferredVersion } : {});
            }
          }
        }
      }
    },
    async getPatientDocumentUrl(path) {
      await authReady;
      if (!currentProfile || !["master", "recepcao", "profissional"].includes(currentProfile.role)) {
        throw new Error("Perfil sem permissão para acessar documentos de pacientes.");
      }
      if (typeof path !== "string" || !path.startsWith("patients/")) {
        throw new Error("Caminho do documento inválido.");
      }
      return await createSignedUrl("favmed-documents", path);
    },
    async uploadPatientDocument(patientId, file) {
      await authReady;
      if (!currentProfile || !["master", "administrador", "recepcao"].includes(currentProfile.role)) {
        throw new Error("Somente a recepção, o Administrador ou o Master podem anexar documentos de pacientes.");
      }
      if (!file || file.size > 50 * 1024 * 1024 || (file.type && file.type !== "application/pdf")) {
        throw new Error("Anexe um PDF válido de até 50 MB.");
      }
      const path = "patients/" + safeSegment(patientId) + "/" + Date.now() + "-" + safeSegment(file.name);
      if (file.size > 6 * 1024 * 1024) {
        await uploadResumable("favmed-documents", path, file);
      } else {
        const { error } = await client.storage.from("favmed-documents").upload(path, file, {
          contentType: "application/pdf", upsert: false
        });
        if (error) throw error;
      }
      // The destination path is generated before upload and is the canonical Storage path.
      const storedPath = path;
      const url = await createSignedUrl("favmed-documents", storedPath);
      return { name: file.name, path: storedPath, url };
    },
    async listSlideshow() {
      await authReady;
      const { data, error } = await client.storage.from("favmed-media").list("media", {
        limit: 1000, sortBy: { column: "name", order: "asc" }
      });
      if (error) throw error;
      const files = (data || []).filter(item => item && item.id && item.name);
      const paths = files.map(item => "media/" + item.name);
      const signedUrls = await createSignedUrls("favmed-media", paths);
      return files.map(item => {
        const path = "media/" + item.name;
        const signedUrl = signedUrls.get(path);
        if (!signedUrl) throw new Error("Não foi possível gerar o link de um arquivo da apresentação.");
        const displayName = item.name.replace(/^\d+_/, "");
        const type = item.metadata && (item.metadata.mimetype || item.metadata.contentType) ||
          (/\.(mp4|webm|ogg|mov|m4v)$/i.test(displayName) ? "video/" + displayName.split(".").pop().toLowerCase() :
           /\.(png|jpg|jpeg|gif|webp|avif)$/i.test(displayName) ? "image/" + displayName.split(".").pop().toLowerCase() : "application/octet-stream");
        return { name: displayName, type, url: signedUrl };
      });
    },
    async uploadSlideshow(file, onProgress) {
      await authReady;
      if (!currentProfile || !["master", "administrador", "recepcao"].includes(currentProfile.role)) {
        throw new Error("Somente a recepção, o Administrador ou o Master podem enviar fotos e vídeos para a sala.");
      }
      if (!file || !/^(image|video)\//i.test(file.type) || file.size > 52428800) {
        throw new Error("Envie uma foto ou vídeo de até 50 MB.");
      }
      const path = "media/" + Date.now() + "_" + safeSegment(file.name);
      if (file.size > 6 * 1024 * 1024) {
        await uploadResumable("favmed-media", path, file, onProgress);
      } else {
        const { error } = await client.storage.from("favmed-media").upload(path, file, {
          contentType: file.type, upsert: false
        });
        if (error) throw error;
      }
      signedUrlCache.delete("favmed-media:" + path);
      return true;
    }
  };
})();