import { fromJS } from 'immutable';
import API from '../api';
import { runWithConcurrency, UPDATE_ALL_CONCURRENCY } from './update-all-pool';

export const CATALOG_SUMMARY_REQUEST = 'CATALOG_SUMMARY_REQUEST';
export const CATALOG_SUMMARY_SUCCESS = 'CATALOG_SUMMARY_SUCCESS';
export const CATALOG_SUMMARY_FAILURE = 'CATALOG_SUMMARY_FAILURE';

export const CATALOG_REQUEST = 'CATALOG_REQUEST';
export const CATALOG_SUCCESS = 'CATALOG_SUCCESS';
export const CATALOG_FAILURE = 'CATALOG_FAILURE';

export const CATALOG_UPDATE_REQUEST = 'CATALOG_UPDATE_REQUEST';
export const CATALOG_UPDATE_SUCCESS = 'CATALOG_UPDATE_SUCCESS';
export const CATALOG_UPDATE_FAILURE = 'CATALOG_UPDATE_FAILURE';

export const CATALOG_UPDATE_ALL_COMPLETE = 'CATALOG_UPDATE_ALL_COMPLETE';

export const PROJECT_SUMMARY_REQUEST = 'PROJECT_SUMMARY_REQUEST';
export const PROJECT_SUMMARY_SUCCESS = 'PROJECT_SUMMARY_SUCCESS';
export const PROJECT_SUMMARY_FAILURE = 'PROJECT_SUMMARY_FAILURE';

export const PROJECT_REQUEST = 'PROJECT_REQUEST';
export const PROJECT_SUCCESS = 'PROJECT_SUCCESS';
export const PROJECT_FAILURE = 'PROJECT_FAILURE';

export const PROJECT_VIEW_SELECT = 'PROJECT_VIEW_SELECT';

export const PROJECT_INSTALL_REQUEST = 'PROJECT_INSTALL_REQUEST';
export const PROJECT_INSTALL_SUCCESS = 'PROJECT_INSTALL_SUCCESS';
export const PROJECT_INSTALL_FAILURE = 'PROJECT_INSTALL_FAILURE';

export const PROJECT_UPDATE_ALL_COMPLETE = 'PROJECT_UPDATE_ALL_COMPLETE';

export const PROJECT_UPDATE_REQUEST = 'PROJECT_UPDATE_REQUEST';
export const PROJECT_UPDATE_SUCCESS = 'PROJECT_UPDATE_SUCCESS';
export const PROJECT_UPDATE_FAILURE = 'PROJECT_UPDATE_FAILURE';

export const PROJECT_REMOVE_REQUEST = 'PROJECT_REMOVE_REQUEST';
export const PROJECT_REMOVE_SUCCESS = 'PROJECT_REMOVE_SUCCESS';
export const PROJECT_REMOVE_FAILURE = 'PROJECT_REMOVE_FAILURE';

export const PROJECT_INSTALL_URL_REQUEST = 'PROJECT_INSTALL_URL_REQUEST';
export const PROJECT_INSTALL_URL_SUCCESS = 'PROJECT_INSTALL_URL_SUCCESS';
export const PROJECT_INSTALL_URL_FAILURE = 'PROJECT_INSTALL_URL_FAILURE';

//
// sync action creators
//

export const catalogSummaryRequest = () => ({ type: CATALOG_SUMMARY_REQUEST });
export const catalogSummarySuccess = (catalogs) => ({ type: CATALOG_SUMMARY_SUCCESS, catalogs });
export const catalogSummaryFailure = (error) => ({ type: CATALOG_SUMMARY_FAILURE, error });

export const catalogRequest = (name) => ({ type: CATALOG_REQUEST, name });
export const catalogSuccess = (name, catalog) => ({ type: CATALOG_SUCCESS, name, catalog });
export const catalogFailure = (name, error) => ({ type: CATALOG_FAILURE, name, error });

export const catalogUpdateRequest = (url) => ({ type: CATALOG_UPDATE_REQUEST, url });
export const catalogUpdateSuccess = (url, catalog) => ({
  type: CATALOG_UPDATE_SUCCESS,
  url,
  catalog,
});
export const catalogUpdateFailure = (error) => ({ type: CATALOG_UPDATE_FAILURE, error });

export const catalogUpdateAllComplete = (successArr, failureArr) => ({
  type: CATALOG_UPDATE_ALL_COMPLETE,
  successArr,
  failureArr,
});

export const projectSummaryRequest = () => ({ type: PROJECT_SUMMARY_REQUEST });
export const projectSummarySuccess = (projects) => ({ type: PROJECT_SUMMARY_SUCCESS, projects });
export const projectSummaryFailure = (error) => ({ type: PROJECT_SUMMARY_FAILURE, error });

export const projectRequest = () => ({ type: PROJECT_REQUEST });
export const projectSuccess = (project) => ({ type: PROJECT_SUCCESS, project });
export const projectFailure = (error) => ({ type: PROJECT_FAILURE, error });

export const projectViewSelect = (component) => ({ type: PROJECT_VIEW_SELECT, component });

export const projectInstallRequest = (catalog, name) => ({
  type: PROJECT_INSTALL_REQUEST,
  catalog,
  name,
});
export const projectInstallSuccess = (project, catalog, name) => ({
  type: PROJECT_INSTALL_SUCCESS,
  project,
  catalog,
  name,
});
export const projectInstallFailure = (error, catalog, name) => ({
  type: PROJECT_INSTALL_FAILURE,
  error,
  catalog,
  name,
});

export const projectUpdateAllComplete = (successArr, failureArr) => ({
  type: PROJECT_UPDATE_ALL_COMPLETE,
  successArr,
  failureArr,
});

export const projectUpdateRequest = (project, name) => ({
  type: PROJECT_UPDATE_REQUEST,
  project,
  name,
});
export const projectUpdateSuccess = (project, name) => ({
  type: PROJECT_UPDATE_SUCCESS,
  project,
  name,
});
export const projectUpdateFailure = (error, project, name) => ({
  type: PROJECT_UPDATE_FAILURE,
  error,
  project,
  name,
});

export const projectRemoveRequest = (project, name) => ({
  type: PROJECT_REMOVE_REQUEST,
  project,
  name,
});
export const projectRemoveSuccess = (project, name) => ({
  type: PROJECT_REMOVE_SUCCESS,
  project,
  name,
});
export const projectRemoveFailure = (error, project, name) => ({
  type: PROJECT_REMOVE_FAILURE,
  error,
  project,
  name,
});

export const projectInstallURLRequest = (url) => ({ type: PROJECT_INSTALL_URL_REQUEST, url });
export const projectInstallURLSuccess = (project, url) => ({
  type: PROJECT_INSTALL_URL_SUCCESS,
  project,
  url,
});
export const projectInstallURLFailure = (error, url) => ({
  type: PROJECT_INSTALL_URL_FAILURE,
  error,
  url,
});

//
// async actions
//

export const getCatalogSummary = (cb) => (dispatch) => {
  dispatch(catalogSummaryRequest());
  return API.getCatalogSummary((catalogs) => {
    const cs = fromJS(catalogs);
    dispatch(catalogSummarySuccess(cs));
    if (cb) {
      cb(cs);
    }
  });
};

export const getCatalogByURL = (url, onSuccess, onFailure) => (dispatch) => {
  dispatch(catalogRequest(url));
  return API.getCatalogByURL(
    url,
    (successResponse) => {
      const c = fromJS(successResponse);
      dispatch(catalogSuccess(url, c));
      if (onSuccess) {
        onSuccess(c);
      }
    },
    (failureResult) => {
      dispatch(catalogFailure(url, failureResult));
      if (onFailure) {
        onFailure(failureResult);
      }
    },
  );
};

export const getCatalog = (name, onSuccess, onFailure) => (dispatch) => {
  dispatch(catalogRequest(name));
  return API.getCatalog(
    name,
    (successResponse) => {
      const c = fromJS(successResponse);
      dispatch(catalogSuccess(name, c));
      if (onSuccess) {
        onSuccess(c);
      }
    },
    (failureResult) => {
      dispatch(catalogFailure(name, failureResult));
      if (onFailure) {
        onFailure(failureResult);
      }
    },
  );
};

export const updateCatalog = (url, onSuccess, onFailure) => (dispatch) => {
  dispatch(catalogUpdateRequest(url));
  return API.updateCatalog(
    url,
    (successResponse) => {
      const catalog = fromJS(successResponse);
      dispatch(catalogUpdateSuccess(url, catalog));
      if (onSuccess) {
        onSuccess(catalog);
      }
    },
    (failureResult) => {
      dispatch(catalogUpdateFailure(failureResult));
      if (onFailure) {
        onFailure(failureResult);
      }
    },
  );
};

export const updateAllCatalogs = (catalogSummary, onComplete) => (dispatch) => {
  const successArr = [];
  const failureArr = [];
  const requestsArr = [];
  catalogSummary.forEach((c) => {
    const name = c.get('name');
    const url = c.get('url');
    dispatch(catalogUpdateRequest(url));
    const promise = new Promise((resolve) => {
      API.updateCatalog(
        url,
        (successResult) => {
          successArr.push({ successResult, url, name });
          const catalog = fromJS(successResult);
          dispatch(catalogUpdateSuccess(url, catalog));
          resolve('resolved');
        },
        (failureResult) => {
          failureArr.push({ failureResult, url, name });
          resolve('resolved');
        },
      );
    });
    requestsArr.push(promise);
  });
  Promise.all(requestsArr).then((_) => {
    dispatch(catalogUpdateAllComplete(successArr, failureArr));
    if (onComplete) {
      onComplete(successArr, failureArr);
    }
  });
};

export const getProjectSummary = (cb) => (dispatch) => {
  dispatch(projectSummaryRequest());
  return API.getProjectSummary((projects) => {
    const ps = fromJS(projects);
    dispatch(projectSummarySuccess(ps));
    if (cb) {
      cb(ps);
    }
  });
};

export const getProject = (name, cb) => (dispatch) => {
  dispatch(projectRequest());
  return API.getProject(name, (project) => {
    const p = fromJS(project);
    dispatch(projectSuccess(p));
    if (cb) {
      cb(p);
    }
  });
};

export const installProject = (catalog, name, onSuccess, onFailure) => (dispatch) => {
  dispatch(projectInstallRequest(catalog, name));
  return API.installProject(
    catalog,
    name,
    (successResult) => {
      dispatch(projectInstallSuccess(successResult, catalog, name));
      if (onSuccess) {
        onSuccess(successResult);
      }
    },
    (failureResult) => {
      dispatch(projectInstallFailure(failureResult, catalog, name));
      if (onFailure) {
        onFailure(failureResult);
      }
    },
  );
};

export const orderResultsByProjectName = (a, b) => a.name.localeCompare(b.name);

export const updateAllProjects = (projects, onProgress, onComplete) => (dispatch) => {
  const successArr = [];
  const failureArr = [];

  const reportProgress = (progress) => {
    if (onProgress) {
      onProgress({
        ...progress,
        failures: failureArr.map(({ name, failureResult }) => ({
          name,
          error: failureResult.error,
        })),
      });
    }
  };

  const { cancel, done } = runWithConcurrency({
    items: projects,
    concurrency: UPDATE_ALL_CONCURRENCY,
    onProgress: reportProgress,
    runItem: (project, signal) => {
      const { url, name } = project;
      dispatch(projectUpdateRequest(url, name));
      return new Promise((resolve) => {
        API.updateProject(
          url,
          (successResult) => {
            successArr.push({ successResult, url, name });
            dispatch(projectUpdateSuccess(url, name));
            resolve('success');
          },
          (failureResult) => {
            failureArr.push({ failureResult, url, name });
            dispatch(projectUpdateFailure(failureResult, url, name));
            resolve('failure');
          },
          signal,
        ).catch((err) => {
          if (err && err.name === 'AbortError') {
            // Clear mutating entry without recording a failure.
            dispatch(projectUpdateSuccess(url, name));
            resolve('aborted');
            return;
          }
          const failureResult = { error: err && err.message ? err.message : String(err) };
          failureArr.push({ failureResult, url, name });
          dispatch(projectUpdateFailure(failureResult, url, name));
          resolve('failure');
        });
      });
    },
  });

  done.then(({ cancelled }) => {
    dispatch(projectUpdateAllComplete(successArr, failureArr));
    if (onComplete) {
      onComplete(successArr, failureArr, { cancelled });
    }
  });

  return cancel;
};

export const updateProject = (project, name, onSuccess, onFailure) => (dispatch) => {
  dispatch(projectUpdateRequest(project, name));
  return API.updateProject(
    project,
    (successResult) => {
      dispatch(projectUpdateSuccess(successResult, project, name));
      if (onSuccess) {
        onSuccess(successResult, name);
      }
    },
    (failureResult) => {
      dispatch(projectUpdateFailure(failureResult, project, name));
      if (onFailure) {
        onFailure(failureResult, name);
      }
    },
  );
};

export const removeProject = (project, name, onSuccess, onFailure) => (dispatch) => {
  dispatch(projectRemoveRequest(project, name));
  return API.removeProject(
    project,
    (successResult) => {
      dispatch(projectRemoveSuccess(successResult, project, name));
      if (onSuccess) {
        onSuccess(successResult, name);
      }
    },
    (failureResult) => {
      dispatch(projectRemoveFailure(failureResult, project, name));
      if (onFailure) {
        onFailure(failureResult, name);
      }
    },
  );
};

export const installProjectFromURL = (url, onSuccess, onFailure) => (dispatch) => {
  dispatch(projectInstallURLRequest(url));
  return API.installProjectFromURL(
    url,
    (successResult) => {
      dispatch(projectInstallSuccess(successResult, url));
      if (onSuccess) {
        onSuccess(successResult);
      }
    },
    (failureResult) => {
      dispatch(projectInstallFailure(failureResult, url));
      if (onFailure) {
        onFailure(failureResult);
      }
    },
  );
};

//
// helpers
//

export const installID = (catalog, name) => `${name}::${catalog}`;
