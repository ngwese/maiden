import React, { Component } from 'react';
import IconButton from '../icon-button';
import { ICONS } from '../svg-icons';
import '../modal-content.css';
import './update-all-dialog.css';

const SYSTEM_RESTART_RECOMMENDATION = 'Run SYSTEM > RESTART to ensure engine changes take effect';

class UpdateAllDialog extends Component {
  constructor(props) {
    super(props);
    this.cancelBatch = null;
    this.state = {
      total: props.projects.length,
      completed: 0,
      active: [],
      failures: [],
      cancelled: false,
      finished: false,
      anyUpdated: false,
      cancelRequested: false,
    };
  }

  componentDidMount() {
    const { projects, updateAllProjects, onBatchSettled } = this.props;
    this.cancelBatch = updateAllProjects(
      projects,
      (progress) => {
        this.setState({
          total: progress.total,
          completed: progress.completed,
          active: progress.active,
          failures: progress.failures,
          cancelled: progress.cancelled,
        });
      },
      (successArr, _failureArr, { cancelled } = {}) => {
        const anyUpdated = (successArr || []).some(
          (entry) => entry.successResult && entry.successResult.updated,
        );
        this.setState({
          finished: true,
          cancelled: Boolean(cancelled),
          active: [],
          anyUpdated,
        });
        if (onBatchSettled) {
          onBatchSettled();
        }
      },
    );
  }

  handleCancel = () => {
    if (this.state.finished || this.state.cancelRequested) {
      return;
    }
    this.setState({ cancelRequested: true });
    if (this.cancelBatch) {
      this.cancelBatch();
    }
  };

  handleOk = () => {
    this.props.onDismiss();
  };

  title() {
    if (!this.state.finished) {
      return 'Updating projects';
    }
    return this.state.cancelled ? 'Update cancelled' : 'Update finished';
  }

  renderButtons() {
    if (!this.state.finished) {
      return (
        <IconButton
          key="cancel"
          action={this.handleCancel}
          tooltipMessage="cancel"
          tooltipPosition="top"
          icon={ICONS.cross}
          color="hsl(0, 0%, 59%)"
          size="24"
          disabled={this.state.cancelRequested}
        />
      );
    }
    return (
      <IconButton
        key="ok"
        action={this.handleOk}
        tooltipMessage="ok"
        tooltipPosition="top"
        icon={ICONS.check}
        color="hsl(0, 0%, 59%)"
        size="30"
      />
    );
  }

  render() {
    const { total, completed, active, failures, anyUpdated, finished } = this.state;
    const percent = total === 0 ? 100 : Math.round((completed / total) * 100);

    return (
      <div className="modal-content update-all-dialog">
        <div className="message-container">
          <span className="message">{this.title()}</span>
          <p />
          <span className="supporting">
            {completed} of {total}
          </span>
          <p />
        </div>
        <div className="update-all-dialog-progress-track">
          <div className="update-all-dialog-progress-bar" style={{ width: `${percent}%` }} />
        </div>
        <div className="update-all-dialog-active">
          {!finished && active.length
            ? `Working on: ${active.join(', ')}`
            : finished
              ? '\u00a0'
              : 'Starting…'}
        </div>
        <div className="update-all-dialog-restart supporting">
          {finished && anyUpdated ? SYSTEM_RESTART_RECOMMENDATION : '\u00a0'}
        </div>
        <div className="update-all-dialog-failures">
          <div className="update-all-dialog-failures-header">Failed</div>
          {failures.length === 0 ? (
            <div className="update-all-dialog-failures-empty">No failures</div>
          ) : (
            <table>
              <tbody>
                {failures.map((entry) => (
                  <tr key={entry.name}>
                    <td className="update-all-dialog-failure-name">{entry.name}</td>
                    <td>{entry.error}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          )}
        </div>
        <div className="button-container">{this.renderButtons()}</div>
      </div>
    );
  }
}

export default UpdateAllDialog;
