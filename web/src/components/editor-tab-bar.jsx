import React, { Component } from 'react';
import cx from 'classname';
import { resourceBasename } from '../model/buffer-project';
import './editor-tab-bar.css';

export const EDITOR_TAB_BAR_HEIGHT = 29;

const EditorTab = (props) => {
  const { tab, isActive, modified, onSelect, onPin, onClose } = props;
  const resource = tab.get('resource');
  const pinned = tab.get('pinned');
  const label = resourceBasename(resource) || resource;

  return (
    <button
      type="button"
      className={cx('editor-tab', {
        'editor-tab-active': isActive,
        'editor-tab-ephemeral': !pinned,
        'editor-tab-modified': modified,
      })}
      onClick={() => onSelect(resource)}
      onDoubleClick={(event) => {
        event.preventDefault();
        if (!pinned) {
          onPin(resource);
        }
      }}
    >
      <span className="editor-tab-label">{label}</span>
      <span
        className="editor-tab-close"
        role="button"
        tabIndex={-1}
        onClick={(event) => {
          event.stopPropagation();
          onClose(resource);
        }}
        onDoubleClick={(event) => event.stopPropagation()}
      >
        <svg
          className="editor-tab-close-icon"
          width="7.5"
          height="7.5"
          viewBox="0 0 10 10"
          aria-hidden="true"
        >
          <path
            d="M1.5 1.5 L8.5 8.5 M8.5 1.5 L1.5 8.5"
            fill="none"
            stroke="currentColor"
            strokeWidth="2.083"
            strokeLinecap="square"
          />
        </svg>
      </span>
    </button>
  );
};

class ProjectBadge extends Component {
  constructor(props) {
    super(props);
    this.state = { open: false };
    this.rootRef = React.createRef();
  }

  componentDidMount() {
    document.addEventListener('mousedown', this.handleDocumentMouseDown, true);
  }

  componentWillUnmount() {
    document.removeEventListener('mousedown', this.handleDocumentMouseDown, true);
  }

  handleDocumentMouseDown = (event) => {
    if (!this.state.open) {
      return;
    }
    const root = this.rootRef.current;
    if (root && !root.contains(event.target)) {
      this.setState({ open: false });
    }
  };

  toggleMenu = () => {
    if (!this.props.hasMenu) {
      return;
    }
    this.setState((state) => ({ open: !state.open }));
  };

  selectScript = (resource) => {
    this.setState({ open: false });
    if (this.props.onSelectPlayScript) {
      this.props.onSelectPlayScript(resource);
    }
  };

  render() {
    const { project, scripts, selectedResource, hasMenu } = this.props;
    if (!project) {
      return <div className="editor-tab-bar-badge" />;
    }

    return (
      <div className="editor-tab-bar-badge" ref={this.rootRef}>
        <button
          type="button"
          className={cx('editor-project-badge', { 'has-menu': hasMenu })}
          onClick={this.toggleMenu}
        >
          <span className="editor-project-badge-name">{project}</span>
          {hasMenu ? (
            <span className="editor-project-badge-caret" aria-hidden="true">
              <svg
                xmlns="http://www.w3.org/2000/svg"
                width="10"
                height="10"
                viewBox="0 0 24 24"
                fill="none"
                stroke="currentColor"
                strokeWidth="2.5"
                strokeLinecap="round"
                strokeLinejoin="round"
              >
                <path d="m6 9 6 6 6-6" />
              </svg>
            </span>
          ) : null}
        </button>
        {hasMenu && this.state.open ? (
          <ul className="editor-project-badge-menu">
            {scripts.map((script) => (
              <li key={script.resource}>
                <button
                  type="button"
                  className="editor-project-badge-menu-item"
                  onClick={() => this.selectScript(script.resource)}
                >
                  <span className="editor-project-badge-menu-check">
                    {script.resource === selectedResource ? '✓' : ''}
                  </span>
                  <span>{script.name}</span>
                </button>
              </li>
            ))}
          </ul>
        ) : null}
      </div>
    );
  }
}

const EditorTabBar = (props) => {
  const {
    tabs,
    activeBuffer,
    buffers,
    project,
    scripts,
    selectedPlayResource,
    onSelect,
    onPin,
    onClose,
    onSelectPlayScript,
  } = props;
  const hasMenu = Boolean(scripts && scripts.length > 1);

  return (
    <div className="editor-tab-bar">
      <div className="editor-tab-bar-tabs">
        {(tabs || []).map((tab) => {
          const resource = tab.get('resource');
          const buffer = buffers && buffers.get(resource);
          return (
            <EditorTab
              key={resource}
              tab={tab}
              isActive={resource === activeBuffer}
              modified={Boolean(buffer && buffer.get('modified'))}
              onSelect={onSelect}
              onPin={onPin}
              onClose={onClose}
            />
          );
        })}
      </div>
      <ProjectBadge
        project={project}
        scripts={scripts || []}
        selectedResource={selectedPlayResource}
        hasMenu={hasMenu}
        onSelectPlayScript={onSelectPlayScript}
      />
    </div>
  );
};

export default EditorTabBar;
