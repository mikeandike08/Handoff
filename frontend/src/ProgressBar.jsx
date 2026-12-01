export default function ProgressBar({ value = 0, label, indeterminate = false, tone = 'normal' }) {
  const classes = ['bar', indeterminate ? 'indeterminate' : '', tone === 'error' ? 'error' : '', tone === 'done' ? 'done' : '']
    .filter(Boolean)
    .join(' ');
  return (
    <div className="progress">
      <div
        className={classes}
        role="progressbar"
        aria-valuemin={0}
        aria-valuemax={100}
        aria-valuenow={indeterminate ? undefined : Math.round(value)}
        aria-label={label}
      >
        <div className="fill" style={indeterminate ? undefined : { width: `${value}%` }} />
      </div>
      {label && <p className="muted small">{label}</p>}
    </div>
  );
}
