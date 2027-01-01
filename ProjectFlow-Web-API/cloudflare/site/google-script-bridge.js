// Compatibility bridge for the existing ProjectFlow UI.
// The fluent google.script.run interface is kept while requests move to Supabase APIs.
(function () {
  'use strict';

  var config = window.projectFlowSupabaseConfig || {};
  var baseUrl = String(config.projectUrl || '').replace(/\/$/, '');
  var apiKey = String(config.publishableKey || '');
  var functionsUrl = String(config.functionsUrl || (baseUrl + '/functions/v1')).replace(/\/$/, '');
  var refreshInFlight = null;

  function activeStorage() {
    try {
      if (localStorage.getItem('currentUser')) return localStorage;
      if (sessionStorage.getItem('currentUser')) return sessionStorage;
    } catch (_error) {}
    return sessionStorage;
  }

  function readTokens() {
    var storage = activeStorage();
    return {
      storage: storage,
      accessToken: storage.getItem('sessionToken') || '',
      refreshToken: storage.getItem('projectFlowRefreshToken') || ''
    };
  }

  function saveTokens(session, storage) {
    storage = storage || activeStorage();
    if (!session || !session.access_token) return;
    storage.setItem('sessionToken', session.access_token);
    storage.setItem('projectFlowRefreshToken', session.refresh_token || '');
    if (typeof window.atapSetSessionToken_ === 'function') window.atapSetSessionToken_(session.access_token);
  }

  function clearTokens() {
    ['sessionStorage', 'localStorage'].forEach(function (name) {
      try {
        var storage = window[name];
        storage.removeItem('projectFlowRefreshToken');
      } catch (_error) {}
    });
  }

  function jwtExpiry(token) {
    try {
      var part = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
      var payload = JSON.parse(atob(part));
      return Number(payload.exp || 0) * 1000;
    } catch (_error) {
      return 0;
    }
  }

  async function responseJson(response) {
    var body = await response.json().catch(function () { return {}; });
    if (!response.ok) throw new Error(body.error || body.message || 'Permintaan ke server gagal (' + response.status + ').');
    return body;
  }

  async function authRequest(payload) {
    var response = await fetch(functionsUrl + '/username-auth', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', apikey: apiKey },
      body: JSON.stringify(payload),
      credentials: 'omit',
      cache: 'no-store'
    });
    return responseJson(response);
  }

  async function refreshAccessToken() {
    if (refreshInFlight) return refreshInFlight;
    var tokens = readTokens();
    if (!tokens.refreshToken) throw new Error('Sesi berakhir. Silakan masuk kembali.');
    refreshInFlight = fetch(baseUrl + '/auth/v1/token?grant_type=refresh_token', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json', apikey: apiKey },
      body: JSON.stringify({ refresh_token: tokens.refreshToken }),
      credentials: 'omit',
      cache: 'no-store'
    }).then(responseJson).then(function (session) {
      saveTokens(session, tokens.storage);
      return session.access_token;
    }).finally(function () { refreshInFlight = null; });
    return refreshInFlight;
  }

  async function accessTokenFor(args) {
    var tokens = readTokens();
    if (!tokens.accessToken && args && typeof args[0] === 'string' && args[0].split('.').length === 3) {
      tokens.accessToken = args[0];
    }
    if (!tokens.accessToken) return '';
    if (jwtExpiry(tokens.accessToken) && jwtExpiry(tokens.accessToken) < Date.now() + 60000) {
      return refreshAccessToken();
    }
    return tokens.accessToken;
  }

  async function callProjectFlowApi(method, args, accessToken) {
    var response = await fetch(functionsUrl + '/projectflow-api', {
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        apikey: apiKey,
        Authorization: accessToken ? 'Bearer ' + accessToken : ''
      },
      body: JSON.stringify({ method: method, args: args || [], accessToken: accessToken || '' }),
      credentials: 'omit',
      cache: 'no-store'
    });
    var result = await responseJson(response);
    var options = args && args[1] || {};
    if (method === 'getWorkflowData' && options.module === 'field-forms' && options.includeFieldFormLogos === true) {
      if (!window.projectFlowFieldFormLogos) {
        await new Promise(function(resolve, reject) {
          var script = document.createElement('script');
          script.src = new URL('./field-form-logos.js', window.location.href).toString();
          script.onload = resolve;
          script.onerror = function() { reject(new Error('Logo Form Lapangan tidak dapat dimuat.')); };
          document.head.appendChild(script);
        });
      }
      result.fieldFormLogos = window.projectFlowFieldFormLogos || {};
    }
    return result;
  }

  async function callPublicMonitor() {
    var response = await fetch(baseUrl + '/rest/v1/rpc/projectflow_monitor', {
      method: 'POST',
      headers: { apikey: apiKey, 'Content-Type': 'application/json', Accept: 'application/json' },
      body: '{}', credentials: 'omit', cache: 'no-store'
    });
    return responseJson(response);
  }

  function makeEvidenceId() {
    if (window.crypto && typeof window.crypto.randomUUID === 'function') return window.crypto.randomUUID();
    var bytes = new Uint8Array(16);
    window.crypto.getRandomValues(bytes);
    return Array.prototype.map.call(bytes, function (value) { return value.toString(16).padStart(2, '0'); }).join('');
  }

  function decodeBase64(value) {
    var binary = atob(String(value || ''));
    var bytes = new Uint8Array(binary.length);
    for (var index = 0; index < binary.length; index++) bytes[index] = binary.charCodeAt(index);
    return bytes;
  }

  async function uploadJobOrderEvidence(jobOrderId, file, accessToken) {
    var safeJobId = String(jobOrderId || '');
    if (!safeJobId || safeJobId.indexOf('/') !== -1 || safeJobId.indexOf('..') !== -1) throw new Error('Nomor Job Order tidak valid untuk unggah bukti.');
    var bytes = decodeBase64(file && file.data);
    var mimeType = String(file && file.mimeType || 'application/octet-stream').toLowerCase();
    if (!bytes.length || bytes.length > 10 * 1024 * 1024) throw new Error('Setiap berkas bukti harus berukuran 1–10 MB.');
    if (!/^(image\/[a-z0-9.+-]+|application\/(pdf|msword|vnd\.[a-z0-9.+-]+)|text\/(plain|csv))$/.test(mimeType)) throw new Error('Jenis berkas bukti tidak didukung.');
    var safeName = String(file.name || 'bukti').replace(/[^a-zA-Z0-9._-]+/g, '_').replace(/\.\.+/g, '.').replace(/^\.+/, '').slice(0, 120) || 'bukti';
    var path = safeJobId + '/' + makeEvidenceId() + '-' + safeName;
    var encodedPath = path.split('/').map(encodeURIComponent).join('/');
    var response = await fetch(baseUrl + '/storage/v1/object/projectflow-evidence/' + encodedPath, {
      method: 'POST',
      headers: {
        apikey: apiKey,
        Authorization: 'Bearer ' + accessToken,
        'Content-Type': mimeType,
        'x-upsert': 'false'
      },
      body: new Blob([bytes], { type: mimeType }),
      credentials: 'omit',
      cache: 'no-store'
    });
    if (!response.ok) {
      var errorBody = await response.json().catch(function () { return {}; });
      throw new Error(errorBody.message || errorBody.error || 'Bukti tidak dapat diunggah ke penyimpanan.');
    }
    return {
      fileId: 'storage:' + path,
      fileName: String(file.name || safeName),
      mimeType: mimeType,
      fileUrl: '',
      previewUrl: '',
      caption: String(file.caption || '')
    };
  }

  async function uploadTaskProgressEvidence(taskId, targetType, targetId, file, accessToken) {
    var safeTaskId = String(taskId || '');
    var safeTargetType = String(targetType || '');
    var safeTargetId = String(targetId || '');
    if (!safeTaskId || /[\\/]|\.\./.test(safeTaskId) || !['task', 'subtask'].includes(safeTargetType) || !safeTargetId || /[\\/]|\.\./.test(safeTargetId)) {
      throw new Error('Tujuan bukti pekerjaan tidak valid.');
    }
    var bytes = decodeBase64(file && file.data);
    var mimeType = String(file && file.mimeType || 'application/octet-stream').toLowerCase();
    if (!bytes.length || bytes.length > 10 * 1024 * 1024) throw new Error('Setiap berkas bukti harus berukuran maksimal 10 MB.');
    if (!/^(image\/[a-z0-9.+-]+|application\/(pdf|msword|vnd\.[a-z0-9.+-]+)|text\/(plain|csv))$/.test(mimeType)) throw new Error('Jenis berkas bukti tidak didukung.');
    var safeName = String(file.name || 'bukti').replace(/[^a-zA-Z0-9._-]+/g, '_').replace(/\.\.+/g, '.').replace(/^\.+/, '').slice(0, 120) || 'bukti';
    var path = safeTaskId + '/' + safeTargetType + '-' + safeTargetId + '/' + makeEvidenceId() + '-' + safeName;
    var encodedPath = path.split('/').map(encodeURIComponent).join('/');
    var response = await fetch(baseUrl + '/storage/v1/object/projectflow-evidence/' + encodedPath, {
      method: 'POST',
      headers: {
        apikey: apiKey,
        Authorization: 'Bearer ' + accessToken,
        'Content-Type': mimeType,
        'x-upsert': 'false'
      },
      body: new Blob([bytes], { type: mimeType }),
      credentials: 'omit',
      cache: 'no-store'
    });
    if (!response.ok) {
      var errorBody = await response.json().catch(function () { return {}; });
      throw new Error(errorBody.message || errorBody.error || 'Bukti tidak dapat diunggah ke penyimpanan.');
    }
    return {
      fileId: 'storage:' + path,
      fileName: String(file.name || safeName),
      mimeType: mimeType,
      fileUrl: '',
      previewUrl: '',
      caption: String(file.caption || '')
    };
  }

  async function uploadTaskWorkReportLogo(file, accessToken) {
    var bytes = decodeBase64(file && file.data);
    var mimeType = String(file && file.mimeType || '').toLowerCase().split(';')[0];
    if (!['image/png', 'image/jpeg', 'image/webp', 'image/gif'].includes(mimeType)) throw new Error('Logo harus berupa PNG, JPG, WEBP, atau GIF.');
    if (!bytes.length || bytes.length > 1.5 * 1024 * 1024) throw new Error('Ukuran logo maksimal 1,5 MB.');
    var safeName = String(file.name || 'logo').replace(/[^a-zA-Z0-9._-]+/g, '_').replace(/\.\.+/g, '.').replace(/^\.+/, '').slice(0, 120) || 'logo';
    var path = 'letterheads/' + makeEvidenceId() + '-' + safeName;
    var response = await fetch(baseUrl + '/storage/v1/object/projectflow-evidence/' + path.split('/').map(encodeURIComponent).join('/'), {
      method: 'POST',
      headers: { apikey: apiKey, Authorization: 'Bearer ' + accessToken, 'Content-Type': mimeType, 'x-upsert': 'false' },
      body: new Blob([bytes], { type: mimeType }), credentials: 'omit', cache: 'no-store'
    });
    if (!response.ok) {
      var errorBody = await response.json().catch(function () { return {}; });
      throw new Error(errorBody.message || errorBody.error || 'Logo tidak dapat diunggah ke penyimpanan.');
    }
    return { fileId: 'storage:' + path, fileName: String(file.name || safeName), mimeType: mimeType };
  }

  async function uploadFieldFormEvidence(file, folderId, accessToken) {
    var bytes = decodeBase64(file && file.data);
    var mimeType = String(file && file.mimeType || '').toLowerCase().split(';')[0];
    if (!['image/jpeg', 'image/png', 'image/webp', 'image/gif'].includes(mimeType)) throw new Error('Lampiran Form Lapangan harus berupa foto JPG, PNG, WEBP, atau GIF.');
    if (!bytes.length || bytes.length > 10 * 1024 * 1024) throw new Error('Ukuran setiap foto maksimal 10 MB.');
    var safeName = String(file.name || 'foto').replace(/[^a-zA-Z0-9._-]+/g, '_').replace(/\.\.+/g, '.').replace(/^\.+/, '').slice(0, 120) || 'foto';
    var path = 'field-forms/' + folderId + '/' + makeEvidenceId() + '-' + safeName;
    var response = await fetch(baseUrl + '/storage/v1/object/projectflow-evidence/' + path.split('/').map(encodeURIComponent).join('/'), {
      method: 'POST',
      headers: { apikey: apiKey, Authorization: 'Bearer ' + accessToken, 'Content-Type': mimeType, 'x-upsert': 'false' },
      body: new Blob([bytes], { type: mimeType }), credentials: 'omit', cache: 'no-store'
    });
    if (!response.ok) {
      var errorBody = await response.json().catch(function () { return {}; });
      throw new Error(errorBody.message || errorBody.error || 'Foto Form Lapangan tidak dapat diunggah.');
    }
    return {
      fileId: 'storage:' + path, fileName: String(file.name || safeName), mimeType: mimeType,
      fileUrl: '', previewUrl: '', caption: String(file.caption || ''), photoDate: String(file.photoDate || ''),
      memberIndex: file.memberIndex
    };
  }

  async function removeJobOrderEvidence(paths, accessToken) {
    if (!paths.length) return;
    await fetch(baseUrl + '/storage/v1/object/projectflow-evidence', {
      method: 'DELETE',
      headers: { apikey: apiKey, Authorization: 'Bearer ' + accessToken, 'Content-Type': 'application/json' },
      body: JSON.stringify({ prefixes: paths }),
      credentials: 'omit',
      cache: 'no-store'
    }).catch(function () {});
  }

  async function invoke(method, args) {
    if (/^(create|update|delete|save|submit|review|add|confirm|verify|mark|record|transition|logout)/i.test(method) && window.__pfWorkflowCache) {
      window.__pfWorkflowCache = Object.create(null);
    }
    if (method === 'resetPassword') {
      return authRequest({ action: 'request-password-reset', identifier: String(args[0] || '') });
    }
    if (method === 'createUser' || method === 'updateUser' || method === 'deleteUser') {
      var userToken = await accessTokenFor(args);
      if (!userToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      var operation = method === 'createUser' ? 'create' : (method === 'updateUser' ? 'update' : 'delete');
      var userId = method === 'createUser' ? '' : String(args[0] || '');
      var userData = method === 'createUser' ? Object.assign({}, args[0] || {}) :
        (method === 'updateUser' ? Object.assign({}, args[1] || {}) : {});
      delete userData.sessionToken;
      return authRequest({ action: 'admin-user', operation: operation, accessToken: userToken, profileId: userId, data: userData });
    }
    if (method === 'login') {
      var response = await authRequest({ action: 'login', username: args[0], password: args[1] });
      var remember = !!(document.getElementById('rememberMe') && document.getElementById('rememberMe').checked);
      var storage = remember ? localStorage : sessionStorage;
      saveTokens(response.session, storage);
      return {
        success: true,
        message: '',
        user: response.user,
        token: response.token || response.session.access_token,
        refreshToken: response.refreshToken || response.session.refresh_token,
        bootstrap: null
      };
    }
    if (method === 'getCurrentUserForSession') {
      var currentToken = await accessTokenFor(args);
      var profile = await authRequest({ action: 'session', accessToken: currentToken });
      return profile.user;
    }
    if (method === 'updateProfile') {
      var profileToken = await accessTokenFor(args);
      var profileData = Object.assign({}, args[1] || {});
      delete profileData.sessionToken;
      var profileResponse = await authRequest({
        action: 'update-profile',
        accessToken: profileToken,
        profileId: String(args[0] || ''),
        profile: profileData
      });
      return profileResponse;
    }
    if (method === 'getPublicMonitoringData') return callPublicMonitor();
    if (method === 'logoutWorkflowSession') {
      var logoutToken = await accessTokenFor(args);
      if (logoutToken) {
        fetch(baseUrl + '/auth/v1/logout', {
          method: 'POST', headers: { apikey: apiKey, Authorization: 'Bearer ' + logoutToken },
          credentials: 'omit', keepalive: true
        }).catch(function () {});
      }
      clearTokens();
      return { success: true };
    }

    var batchEvidenceMap = {
      getFieldFormEvidenceImagesForSession: { singular: 'getFieldFormEvidenceImageForSession', cache: '__pfFieldFormImgCache', emptyError: 'Foto tidak dapat dimuat.' },
      getTaskProgressEvidenceImagesForSession: { singular: 'getTaskProgressEvidenceImageForSession', cache: '__pfTaskEvidenceImgCache', emptyError: 'Foto bukti tidak dapat dimuat.' },
      getJobOrderEvidenceImagesForSession: { singular: 'getJobOrderEvidenceImageForSession', cache: '__pfJobOrderEvidenceImgCache', emptyError: 'Foto bukti Job Order tidak dapat dimuat.' }
    };
    if (batchEvidenceMap[method]) {
      var batchCfg = batchEvidenceMap[method];
      var batchToken = await accessTokenFor(args);
      if (!batchToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      var entityId = String(args[1] || '');
      var batchFileIds = Array.isArray(args[2]) ? args[2].map(String).filter(Boolean).slice(0, 20) : [];
      if (!batchFileIds.length) return [];
      window[batchCfg.cache] = window[batchCfg.cache] || Object.create(null);
      var imgCache = window[batchCfg.cache];
      var readSingleEvidenceImage_ = async function (token, fileId) {
        var cacheKey = entityId + '::' + fileId;
        var cached = imgCache[cacheKey];
        if (cached && cached.expiresAt > Date.now()) return cached.value;
        var attempt = 0;
        while (attempt < 2) {
          attempt++;
          try {
            var image = await callProjectFlowApi(batchCfg.singular, [token, entityId, fileId], token);
            var merged = Object.assign({ fileId: fileId }, image || {});
            if (merged.dataUrl || merged.fileUrl) {
              imgCache[cacheKey] = { value: merged, expiresAt: Date.now() + 10 * 60 * 1000 };
            }
            return merged;
          } catch (error) {
            if (/401|sesi|token/i.test(String(error && error.message || ''))) throw error;
            if (attempt >= 2) return { fileId: fileId, error: String(error && error.message || batchCfg.emptyError) };
            await new Promise(function (r) { setTimeout(r, 450); });
          }
        }
      };
      var readBatchEvidenceImages_ = async function (token) {
        var results = new Array(batchFileIds.length);
        var nextIdx = 0;
        var worker = async function () {
          while (nextIdx < batchFileIds.length) {
            var idx = nextIdx++;
            results[idx] = await readSingleEvidenceImage_(token, batchFileIds[idx]);
          }
        };
        await Promise.all(Array.from({ length: Math.min(3, batchFileIds.length) }, worker));
        return results;
      };
      try {
        return await readBatchEvidenceImages_(batchToken);
      } catch (batchImageError) {
        if (/401|sesi|token/i.test(String(batchImageError && batchImageError.message || '')) && readTokens().refreshToken) {
          return await readBatchEvidenceImages_(await refreshAccessToken());
        }
        throw batchImageError;
      }
    }

    if (method === 'updateJobOrderProgress') {
      var evidenceFiles = Array.isArray(args[4]) ? args[4] : [];
      var existingEdits = Array.isArray(args[5]) ? args[5] : [];
      if ((!evidenceFiles.length && !existingEdits.length) || evidenceFiles.length > 10) throw new Error('Lampirkan 1 sampai 10 file bukti.');
      var totalBytes = evidenceFiles.reduce(function (total, file) { return total + Math.floor(String(file.data || '').length * 3 / 4); }, 0);
      if (totalBytes > 25 * 1024 * 1024) throw new Error('Jumlah ukuran bukti maksimal 25 MB.');
      var evidenceToken = await accessTokenFor(args);
      if (!evidenceToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      try {
        return await callProjectFlowApi(method, args, evidenceToken);
      } catch (apiError) {
        if (/401|sesi|token/i.test(String(apiError.message || '')) && readTokens().refreshToken) {
          var refreshedEvidenceToken = await refreshAccessToken();
          return await callProjectFlowApi(method, args, refreshedEvidenceToken);
        }
        throw apiError;
      }
    }

    if (method === 'submitTaskProgressUpdate') {
      var progressData = Object.assign({}, args[0] || {});
      var progressEvidenceFiles = Array.isArray(progressData.evidenceFiles) ? progressData.evidenceFiles : [];
      if (!progressEvidenceFiles.length || progressEvidenceFiles.length > 10) throw new Error('Lampirkan 1 sampai 10 file bukti.');
      var progressTotalBytes = progressEvidenceFiles.reduce(function (total, file) {
        return total + Number(file.size || Math.floor(String(file.data || '').length * 3 / 4));
      }, 0);
      if (progressTotalBytes > 25 * 1024 * 1024) throw new Error('Jumlah ukuran bukti maksimal 25 MB.');
      var progressToken = await accessTokenFor(args);
      if (!progressToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      try {
        return await callProjectFlowApi(method, [progressData], progressToken);
      } catch (progressApiError) {
        if (/401|sesi|token/i.test(String(progressApiError.message || '')) && readTokens().refreshToken) {
          var refreshedProgressToken = await refreshAccessToken();
          return await callProjectFlowApi(method, [progressData], refreshedProgressToken);
        }
        throw progressApiError;
      }
    }

    if (method === 'saveFieldForm' || method === 'saveWorkPermitForm' || method === 'saveDeliveryNoteForm') {
      var formToken = await accessTokenFor(args);
      if (!formToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      var isEditingForm = Boolean(args[1] && args[1].id);
      var isOptionalPhotos = method === 'saveDeliveryNoteForm';
      var formFiles = Array.isArray(args[2]) ? args[2] : [];
      if ((!isEditingForm && !isOptionalPhotos && !formFiles.length) || formFiles.length > 10) {
        throw new Error(isOptionalPhotos ? 'Maksimal 10 foto bukti untuk satu Surat Jalan.' : 'Lampiran harus berjumlah 1 sampai 10 foto.');
      }
      if (isEditingForm && window.__pfFieldFormImgCache) {
        window.__pfFieldFormImgCache = Object.create(null);
      }
      var formTotalBytes = formFiles.reduce(function (total, file) {
        return total + Number(file.size || Math.floor(String(file.data || '').length * 3 / 4));
      }, 0);
      if (formTotalBytes > 25 * 1024 * 1024) throw new Error('Jumlah seluruh foto maksimal 25 MB.');
      var folderId = makeEvidenceId();
      var formArgs = args.slice();
      formArgs[1] = Object.assign({}, args[1] || {}, { evidenceBatchId: folderId });
      if (window.__pfWorkflowCache) window.__pfWorkflowCache = Object.create(null);
      if (method === 'saveFieldForm' || method === 'saveDeliveryNoteForm') {
        try {
          return await callProjectFlowApi(method, formArgs, formToken);
        } catch (formApiError) {
          if (/401|sesi|token/i.test(String(formApiError.message || '')) && readTokens().refreshToken) {
            var refreshedFormToken = await refreshAccessToken();
            return await callProjectFlowApi(method, formArgs, refreshedFormToken);
          }
          throw formApiError;
        }
      }
      // The API moves both SIK identity photos and its team roster to the private Drive bridge.
      // Keep the original file payload here; do not place NIK/photos in Supabase Storage.
      try {
        return await callProjectFlowApi(method, formArgs, formToken);
      } catch (formApiError) {
        if (/401|sesi|token/i.test(String(formApiError.message || '')) && readTokens().refreshToken) {
          var refreshedFormToken = await refreshAccessToken();
          return await callProjectFlowApi(method, formArgs, refreshedFormToken);
        }
        throw formApiError;
      }
    }

    if (method === 'saveTaskWorkReportLetterheadForSession' && args[2] && args[2].data) {
      var logoToken = await accessTokenFor(args);
      if (!logoToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      var uploadedLogo = await uploadTaskWorkReportLogo(args[2], logoToken);
      var logoArgs = args.slice();
      logoArgs[2] = uploadedLogo;
      try {
        try {
          return await callProjectFlowApi(method, logoArgs, logoToken);
        } catch (logoApiError) {
          if (/401|sesi|token/i.test(String(logoApiError.message || '')) && readTokens().refreshToken) {
            var refreshedLogoToken = await refreshAccessToken();
            return await callProjectFlowApi(method, logoArgs, refreshedLogoToken);
          }
          throw logoApiError;
        }
      } catch (logoSaveError) {
        await removeJobOrderEvidence([uploadedLogo.fileId.slice('storage:'.length)], logoToken);
        throw logoSaveError;
      }
    }

    if (method === 'saveWorkflowDocument') {
      var documentToken = await accessTokenFor(args);
      if (!documentToken) throw new Error('Sesi tidak ditemukan. Silakan masuk kembali.');
      var documentFile = args[3] || null;
      var documentArgs = args.slice();
      documentArgs[2] = Object.assign({}, args[2] || {});
      documentArgs[3] = documentFile;
      try {
        return await callProjectFlowApi(method, documentArgs, documentToken);
      } catch (documentSaveError) {
        if (/401|sesi|token/i.test(String(documentSaveError.message || '')) && readTokens().refreshToken) {
          var refreshedDocumentToken = await refreshAccessToken();
          return await callProjectFlowApi(method, documentArgs, refreshedDocumentToken);
        }
        throw documentSaveError;
      }
    }

    var isWriteMethod = /^(create|update|delete|save|submit|review|add|confirm|verify|mark|record|transition)/i.test(method);
    if (isWriteMethod && window.__pfWorkflowCache) {
      window.__pfWorkflowCache = Object.create(null);
    }

    if (method === 'getWorkflowData') {
      window.__pfWorkflowCache = window.__pfWorkflowCache || Object.create(null);
      var wfOpts = args && args[1] || {};
      var wfCacheKey = JSON.stringify({
        m: wfOpts.module || 'default',
        b: !!wfOpts.bootstrap,
        jf: wfOpts.jobOrderFilters || null,
        ff: wfOpts.fieldFormFilters || null,
        pd: wfOpts.projectDetailId || null
      });
      var wfCached = window.__pfWorkflowCache[wfCacheKey];
      if (wfCached && wfCached.expiresAt > Date.now() && !wfOpts.forceRefresh) {
        var cloned = Object.assign({}, wfCached.value);
        if (wfOpts.includeFieldFormLogos && window.projectFlowFieldFormLogos) {
          cloned.fieldFormLogos = window.projectFlowFieldFormLogos;
        }
        return cloned;
      }
      var wfToken = await accessTokenFor(args);
      var wfRes;
      try {
        wfRes = await callProjectFlowApi(method, args, wfToken);
      } catch (wfErr) {
        if (/401|sesi|token/i.test(String(wfErr.message || '')) && readTokens().refreshToken) {
          wfToken = await refreshAccessToken();
          wfRes = await callProjectFlowApi(method, args, wfToken);
        } else {
          throw wfErr;
        }
      }
      window.__pfWorkflowCache[wfCacheKey] = { value: wfRes, expiresAt: Date.now() + 45000 };
      return wfRes;
    }

    var accessToken = await accessTokenFor(args);
    var response;
    try {
      response = await callProjectFlowApi(method, args, accessToken);
    } catch (error) {
      if (/401|sesi|token/i.test(String(error.message || '')) && readTokens().refreshToken) {
        accessToken = await refreshAccessToken();
        response = await callProjectFlowApi(method, args, accessToken);
      } else {
        throw error;
      }
    }
    return response;
  }

  function createRunner(handlers) {
    handlers = handlers || {};
    return new Proxy({}, {
      get: function (_target, property) {
        if (property === 'withSuccessHandler') return function (handler) { return createRunner(Object.assign({}, handlers, { success: handler })); };
        if (property === 'withFailureHandler') return function (handler) { return createRunner(Object.assign({}, handlers, { failure: handler })); };
        if (property === 'withUserObject') return function (value) { return createRunner(Object.assign({}, handlers, { userObject: value })); };
        if (property === 'then') return undefined;
        return function () {
          var args = Array.prototype.slice.call(arguments);
          invoke(String(property), args).then(function (result) {
            if (typeof handlers.success === 'function') handlers.success(result, handlers.userObject);
          }).catch(function (error) {
            if (typeof handlers.failure === 'function') handlers.failure(error, handlers.userObject);
            else if (typeof window.showToast === 'function') window.showToast(error.message || 'Permintaan gagal.', 'error');
          });
        };
      }
    });
  }

  window.google = window.google || {};
  window.google.script = window.google.script || {};
  window.google.script.run = createRunner();
  window.projectFlowSupabaseBridge = { invoke: invoke, readTokens: readTokens, saveTokens: saveTokens };

  function handleSupabaseInviteRedirect() {
    var params;
    try { params = new URLSearchParams(window.location.hash.replace(/^#/, '')); } catch (_error) { return; }
    var token = params.get('access_token');
    var refreshToken = params.get('refresh_token');
    var type = params.get('type');
    if (!token || !refreshToken || (type !== 'invite' && type !== 'recovery')) return;
    sessionStorage.setItem('sessionToken', token);
    sessionStorage.setItem('projectFlowRefreshToken', refreshToken);
    try { history.replaceState(null, '', location.pathname + location.search); } catch (_error) {}

    document.addEventListener('DOMContentLoaded', async function () {
      var profile;
      try {
        var response = await authRequest({ action: 'session', accessToken: token });
        profile = response.user;
      } catch (error) {
        showPasswordForm(error.message || 'Tautan undangan sudah tidak berlaku. Minta Admin mengirim undangan baru.');
        return;
      }
      showPasswordForm('', profile);
    }, { once: true });

    function showPasswordForm(errorMessage, profile) {
      var overlay = document.createElement('div');
      overlay.id = 'projectFlowInvitePasswordOverlay';
      overlay.style.cssText = 'position:fixed;inset:0;z-index:100000;background:rgba(4,10,20,.88);display:grid;place-items:center;padding:20px;font-family:system-ui,sans-serif';
      var card = document.createElement('form');
      card.style.cssText = 'width:min(440px,100%);padding:28px;border:1px solid #24364d;border-radius:18px;background:#121d2e;color:#e2e8f0;box-shadow:0 20px 80px rgba(0,0,0,.45)';
      card.innerHTML = '<h2 style="font-size:22px;margin:0 0 8px">Aktifkan akun ProjectFlow</h2>' +
        '<p style="margin:0 0 18px;color:#9aadc5">' + (profile ? 'Halo, ' + String(profile.fullName || profile.username).replace(/[&<>"']/g, '') + '. Buat password baru untuk melanjutkan.' : 'Tautan tidak dapat dipakai. Silakan hubungi Administrator.') + '</p>' +
        (errorMessage ? '<p style="padding:10px;border-radius:8px;background:#3b1f2b;color:#fb7185">' + String(errorMessage).replace(/[&<>"']/g, '') + '</p>' : '') +
        (profile ? '<label for="projectFlowInvitePassword" style="display:block;margin:12px 0 6px">Password baru</label><input id="projectFlowInvitePassword" type="password" minlength="8" maxlength="100" required autocomplete="new-password" style="box-sizing:border-box;width:100%;padding:12px;border-radius:9px;border:1px solid #35506e;background:#09111d;color:#e2e8f0"><label for="projectFlowInvitePasswordConfirm" style="display:block;margin:12px 0 6px">Ulangi password</label><input id="projectFlowInvitePasswordConfirm" type="password" minlength="8" maxlength="100" required autocomplete="new-password" style="box-sizing:border-box;width:100%;padding:12px;border-radius:9px;border:1px solid #35506e;background:#09111d;color:#e2e8f0"><small style="display:block;margin-top:8px;color:#9aadc5">Minimal 8 karakter.</small><button type="submit" style="margin-top:18px;width:100%;padding:12px;border:0;border-radius:9px;background:#00c9f5;color:#06111b;font-weight:700">Simpan password</button>' : '<button type="button" id="projectFlowInviteClose" style="margin-top:10px;width:100%;padding:12px;border:1px solid #35506e;border-radius:9px;background:transparent;color:#e2e8f0">Kembali ke login</button>');
      overlay.appendChild(card);
      document.body.appendChild(overlay);
      var close = document.getElementById('projectFlowInviteClose');
      if (close) close.addEventListener('click', function () { overlay.remove(); });
      if (!profile) return;
      card.addEventListener('submit', async function (event) {
        event.preventDefault();
        var password = document.getElementById('projectFlowInvitePassword').value;
        var confirmation = document.getElementById('projectFlowInvitePasswordConfirm').value;
        if (password.length < 8 || password.length > 100) { alert('Password harus 8–100 karakter.'); return; }
        if (password !== confirmation) { alert('Konfirmasi password tidak cocok.'); return; }
        var button = card.querySelector('button[type="submit"]');
        button.disabled = true;
        button.textContent = 'Menyimpan…';
        try {
          await authRequest({ action: 'update-profile', accessToken: token, profileId: String(profile.id), profile: { password: password } });
          card.innerHTML = '<h2 style="font-size:22px;margin:0 0 8px">Akun siap digunakan</h2><p style="margin:0 0 18px;color:#9aadc5">Password tersimpan. Masuk memakai username ProjectFlow dan password baru.</p><button type="button" style="width:100%;padding:12px;border:0;border-radius:9px;background:#00c9f5;color:#06111b;font-weight:700">Ke halaman login</button>';
          card.querySelector('button').addEventListener('click', function () {
            overlay.remove();
            var usernameInput = document.getElementById('loginUsername');
            if (usernameInput) { usernameInput.value = profile.username || ''; usernameInput.focus(); }
            var passwordInput = document.getElementById('loginPassword');
            if (passwordInput) passwordInput.focus();
          });
        } catch (error) {
          button.disabled = false;
          button.textContent = 'Simpan password';
          alert(error.message || 'Password belum dapat disimpan.');
        }
      });
    }
  }

  if (document.readyState === 'loading') handleSupabaseInviteRedirect();
  else handleSupabaseInviteRedirect();
})();
