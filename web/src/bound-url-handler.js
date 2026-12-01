import { Component } from 'react';
import { connect } from 'react-redux';
import { bufferSelect, directoryReadRecursive } from './model/edit-actions';
import { isEditPath, pathToResource } from './url-utils';
import { USER_DATA_PATH } from './constants';

// This might be better as a hook (not much of a class),
// but they are only supported in react-redux ^7.1
class UrlHandler extends Component {
  constructor(props) {
    super(props);
    this._loadedPath = '';
  }

  componentDidMount() {
    this.showFileFromUrl();
  }

  componentDidUpdate() {
    this.showFileFromUrl();
  }

  showFileFromUrl() {
    const { pathname } = this.props;
    if (!isEditPath(pathname) || pathname === this._loadedPath) {
      return;
    }

    const resource = pathToResource(pathname);
    this.props.bufferSelect(resource);

    // Before the dust root exists, startup rehydrate expands activeBuffer after
    // rootList — avoids a parallel tree walk that flashes the explorer.
    if (this.props.hasDustRoot) {
      this.props.directoryReadRecursive(resource);
    }

    this._loadedPath = pathname;
  }

  render() {
    return null;
  }
}

const mapStateToProps = (state) => {
  const { hash } = state.router.location;
  return {
    pathname: hash && hash[0] === '#' ? hash.substring(1) : '',
    hasDustRoot: state.edit.rootNodes.some((n) => n.get('name') === USER_DATA_PATH),
  };
};

const mapDispatchToProps = (dispatch) => ({
  bufferSelect: (resource) => {
    dispatch(bufferSelect(resource));
  },
  directoryReadRecursive: (resource) => {
    dispatch(directoryReadRecursive(resource));
  },
});

const BoundUrlHandler = connect(mapStateToProps, mapDispatchToProps)(UrlHandler);
export default BoundUrlHandler;
